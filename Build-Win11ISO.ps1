#Requires -RunAsAdministrator
#Requires -Version 5.1
<#
.SYNOPSIS
    End-to-end pipeline: download Windows 11 UUP files and assemble an ISO image.

.DESCRIPTION
    Combines two stages in a single script:

      Phase Download — queries the UUP Dump API, finds the latest Retail build of
                       Windows 11 24H2 (x64), downloads tools (aria2c, 7zr, converter),
                       retrieves the aria2 script from UUP Dump, and fetches UUP files
                       directly from Microsoft servers.

      Phase Build    — extracts uup-converter-wimlib, applies ConvertConfig.ini,
                       runs convert-UUP.cmd, verifies the ISO (SHA-256), optionally
                       moves it to OutputISO, and cleans up temporary files.

    Result: a ready-to-use Windows 11 Pro ISO image.

.PARAMETER WorkDir
    Working directory for all intermediate and output files.
    Default: %USERPROFILE%\Downloads\Win11Pro_UUP

.PARAMETER Phase
    Controls which stages are executed:
      All      — download UUP files AND build the ISO (default)
      Download — download UUP files only (no build)
      Build    — build ISO from already-downloaded UUP files only

.PARAMETER Lang
    Image language tag. Default: en-us
    Examples: en-us, ru-ru, de-de, fr-fr, zh-cn

.PARAMETER Edition
    Windows edition. Default: professional
    Allowed: professional | home | enterprise | education

.PARAMETER Architecture
    Target architecture. Default: amd64
    Allowed: amd64 | arm64

.PARAMETER Channel
    Update channel. Default: Retail
    Allowed: Retail | WIF (Insider Fast) | WIS (Insider Slow) | RP (Release Preview)

.PARAMETER Compression
    Image compression type:
      wim — standard compression, ISO ~5 GB, faster build
      esd — solid ESD compression,  ISO ~3.5 GB, slower build
    Default: wim

.PARAMETER OutputISO
    Destination folder for the finished ISO. Default: WorkDir (ISO stays in place).

.PARAMETER KeepUUPs
    Preserve the UUPs\ folder after the build (deleted by default).

.EXAMPLE
    # Full pipeline (download + build):
    .\Build-Win11ISO.ps1

    # Download only, Russian language:
    .\Build-Win11ISO.ps1 -Phase Download -Lang ru-ru

    # Build only from already-downloaded files:
    .\Build-Win11ISO.ps1 -Phase Build -Compression esd

    # Full pipeline with custom paths:
    .\Build-Win11ISO.ps1 -WorkDir D:\ISO_Build -OutputISO D:\Images -Lang ru-ru -Compression esd

    # Remote one-liner:
    & ([scriptblock]::Create((irm 'https://raw.githubusercontent.com/CleoWixom/ps1.scripts/main/Build-Win11ISO.ps1'))) -Lang ru-ru

.NOTES
    Requirements:
      - Windows 10/11, PowerShell 5.1+
      - Administrator rights (DISM requires admin)
      - Internet connection (for Phase All / Download)
      - ~12-15 GB free disk space on the target drive

    Sources:
      API:       https://api.uupdump.net/listid.php
      Converter: https://git.uupdump.net/uup-dump/converter
      aria2c:    https://uupdump.net/misc/aria2c.exe
#>

[CmdletBinding()]
param(
    [string] $WorkDir      = "$env:USERPROFILE\Downloads\Win11Pro_UUP",

    [ValidateSet('All', 'Download', 'Build')]
    [string] $Phase        = 'All',

    # ── Download phase parameters ────────────────────────────────────────────
    [string] $Lang         = 'en-us',

    [ValidateSet('professional', 'home', 'enterprise', 'education')]
    [string] $Edition      = 'professional',

    [ValidateSet('amd64', 'arm64')]
    [string] $Architecture = 'amd64',

    [ValidateSet('Retail', 'WIF', 'WIS', 'RP')]
    [string] $Channel      = 'Retail',

    # ── Build phase parameters ───────────────────────────────────────────────
    [ValidateSet('wim', 'esd')]
    [string] $Compression  = 'wim',

    [string] $OutputISO    = '',

    [switch] $KeepUUPs
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # suppress Invoke-WebRequest progress bar

# ─────────────────────────────────────────────────────────────────────────────
# BUG FIX: initialise summary variables at script scope so the final summary
# block does not throw "variable not defined" under Set-StrictMode when only
# the Download phase is executed (Build phase is skipped and never assigns them).
# ─────────────────────────────────────────────────────────────────────────────
$finalIsoPath = $null
$isoHash      = $null

# ═══════════════════════════════════════════════════════════════════════════════
# HELPER FUNCTIONS
# ═══════════════════════════════════════════════════════════════════════════════

function Write-Step { param([int]$n, [string]$msg) Write-Host "`n[$n] $msg" -ForegroundColor Cyan }
function Write-OK   { param([string]$msg) Write-Host "  OK  $msg" -ForegroundColor Green }
function Write-Warn { param([string]$msg) Write-Host "  !!  $msg" -ForegroundColor Yellow }
function Write-Fail {
    param([string]$msg)
    Write-Host "  ERR $msg" -ForegroundColor Red
    throw $msg
}

function Test-AdminRights {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-HumanSize {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return '{0:N2} GB'  -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N1} MB'  -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return '{0:N0} KB'  -f ($Bytes / 1KB) }
    return "$Bytes B"
}

function Get-SHA256 {
    param([string]$FilePath)
    return (Get-FileHash -Path $FilePath -Algorithm SHA256).Hash.ToLower()
}

function Invoke-DownloadFile {
    param([string]$Uri, [string]$OutFile, [string]$Label = '')
    Write-Host "  -> $Label" -NoNewline
    try {
        Invoke-WebRequest -UseBasicParsing -Uri $Uri -OutFile $OutFile -ErrorAction Stop
        $sz = (Get-Item $OutFile).Length
        Write-Host "  OK  ($(Get-HumanSize $sz))" -ForegroundColor Green
    } catch {
        Write-Fail "Failed to download ${Uri}: $_"
    }
}

function Test-UrlAlive {
    param([string]$Uri, [int]$TimeoutSec = 15)
    try {
        $r = Invoke-WebRequest -UseBasicParsing -Uri $Uri -Method Head `
                               -TimeoutSec $TimeoutSec -ErrorAction Stop
        return $r.StatusCode -eq 200
    } catch { return $false }
}

# ═══════════════════════════════════════════════════════════════════════════════
# PATH RESOLUTION — done before any checks so disk-space verification already
# knows the target drive even when WorkDir is a relative path.
# ═══════════════════════════════════════════════════════════════════════════════

$WorkDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($WorkDir)

if ($OutputISO -ne '') {
    $OutputISO = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputISO)
}

# Derived paths (shared by both phases)
$filesDir          = Join-Path $WorkDir 'files'
$uupsDir           = Join-Path $WorkDir 'UUPs'
$metadataPath      = Join-Path $WorkDir 'build_metadata.json'
$convertConfigPath = Join-Path $WorkDir 'ConvertConfig.ini'
$convertCmdPath    = Join-Path $WorkDir 'convert-UUP.cmd'
$aria2Exe          = Join-Path $filesDir 'aria2c.exe'
$sevenZrExe        = Join-Path $filesDir '7zr.exe'
$converterArchive  = Join-Path $filesDir 'uup-converter-wimlib.7z'
$aria2ScriptPath   = Join-Path $filesDir 'aria2_script.txt'

# ═══════════════════════════════════════════════════════════════════════════════
# STEP 0 — PRE-FLIGHT CHECKS
# ═══════════════════════════════════════════════════════════════════════════════
Write-Step 0 'Pre-flight checks'

# --- Administrator rights ---
if (-not (Test-AdminRights)) {
    Write-Fail 'Script requires administrator rights (DISM). Restart PowerShell as Administrator.'
}
Write-OK 'Administrator rights confirmed'

# --- ExecutionPolicy ---
$policy = Get-ExecutionPolicy -Scope Process
if ($policy -eq 'Restricted') {
    Write-Fail "ExecutionPolicy = Restricted. Run: Set-ExecutionPolicy Bypass -Scope Process"
}
Write-OK "ExecutionPolicy: $policy"

# --- Free disk space (~12 GB required) ---
try {
    $qualifier   = Split-Path $WorkDir -Qualifier        # 'C:', 'D:', etc.
    $driveLetter = $qualifier.TrimEnd(':')
    $disk        = Get-PSDrive $driveLetter -ErrorAction SilentlyContinue
    if ($disk) {
        if ($disk.Free -lt 12GB) {
            Write-Warn ("Less than 12 GB free on {0} (available: {1}). May be insufficient." `
                        -f $qualifier, (Get-HumanSize $disk.Free))
        } else {
            Write-OK ("Free space on ${qualifier}: " + (Get-HumanSize $disk.Free))
        }
    }
} catch { Write-Warn 'Could not check free disk space.' }

# --- UUP Dump reachability (Download phase only) ---
if ($Phase -in 'All', 'Download') {
    if (-not (Test-UrlAlive 'https://uupdump.net/')) {
        Write-Fail 'UUP Dump is unreachable. Check your internet connection.'
    }
    Write-OK 'UUP Dump is reachable'
}

# ═══════════════════════════════════════════════════════════════════════════════
# DOWNLOAD PHASE
# ═══════════════════════════════════════════════════════════════════════════════
if ($Phase -in 'All', 'Download') {

    # ── Step 1 — Query API for the latest build ───────────────────────────────
    Write-Step 1 'UUP Dump API — searching for latest Windows 11 24H2 build'

    $apiUrl = 'https://api.uupdump.net/listid.php?search=Windows+11&sortByDate=1'
    try {
        $apiResponse = Invoke-RestMethod -UseBasicParsing -Uri $apiUrl -ErrorAction Stop
    } catch {
        Write-Fail "UUP Dump API error (${apiUrl}): $_"
    }

    # The API returns an object whose keys are build UUIDs
    $builds = @($apiResponse.response.builds.PSObject.Properties.Value)
    if ($builds.Count -eq 0) {
        Write-Fail 'API returned an empty build list. The response format may have changed.'
    }
    Write-Host "  Total builds received: $($builds.Count)"

    # Filter: architecture + channel + Windows 11 + 24H2 series (26100.x)
    $filtered = @($builds | Where-Object {
        $_.arch  -eq $Architecture -and
        $_.ring  -eq $Channel      -and
        $_.title -match 'Windows 11' -and
        $_.build -match '^26100\.'
    })

    if ($filtered.Count -eq 0) {
        Write-Warn "No builds found (arch=$Architecture, ring=$Channel, 24H2). Retrying without channel filter..."
        $filtered = @($builds | Where-Object {
            $_.arch  -eq $Architecture -and
            $_.title -match 'Windows 11' -and
            $_.build -match '^26100\.'
        })
    }

    if ($filtered.Count -eq 0) {
        Write-Fail "No matching builds found. Check parameters or visit https://uupdump.net/"
    }

    $latestBuild = $filtered[0]
    $buildId     = $latestBuild.uuid
    $buildTitle  = $latestBuild.title
    $buildNumber = $latestBuild.build

    Write-OK "Build found: $buildTitle"
    Write-Host "  UUID:    $buildId"
    Write-Host "  Build:   $buildNumber"
    Write-Host "  Channel: $($latestBuild.ring)"

    # ── Step 2 — Create working directories ───────────────────────────────────
    Write-Step 2 "Preparing working directory: $WorkDir"

    foreach ($dir in @($WorkDir, $filesDir, $uupsDir)) {
        if (-not (Test-Path $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            Write-OK "Created: $dir"
        } else {
            Write-OK "Exists:  $dir"
        }
    }

    # ── Step 3 — Download tools ────────────────────────────────────────────────
    Write-Step 3 'Downloading tools'

    $tools = @(
        @{ Name = 'aria2c.exe';              Url = 'https://uupdump.net/misc/aria2c.exe' }
        @{ Name = '7zr.exe';                 Url = 'https://uupdump.net/misc/7zr.exe' }
        @{ Name = 'uup-converter-wimlib.7z'; Url = 'https://uupdump.net/misc/uup-converter-wimlib.7z' }
    )

    foreach ($tool in $tools) {
        $dest = Join-Path $filesDir $tool.Name
        if (Test-Path $dest) {
            Write-OK "$($tool.Name) — already downloaded, skipping"
        } else {
            Invoke-DownloadFile -Uri $tool.Url -OutFile $dest -Label $tool.Name
        }
    }

    # ── Step 4 — Fetch aria2 download script ──────────────────────────────────
    Write-Step 4 'Fetching aria2 download script'

    # aria2=2 — format that includes cumulative updates
    $aria2ScriptUrl = "https://uupdump.net/get.php?id=${buildId}&pack=${Lang}&edition=${Edition}&aria2=2"
    Write-Host "  URL: $aria2ScriptUrl"
    Invoke-DownloadFile -Uri $aria2ScriptUrl -OutFile $aria2ScriptPath -Label 'aria2 script'

    $scriptContent = Get-Content $aria2ScriptPath -Raw -ErrorAction SilentlyContinue
    if ($null -eq $scriptContent -or $scriptContent.Trim() -eq '') {
        Write-Fail 'Downloaded aria2 script is empty. Verify the lang/edition parameters.'
    }
    if ($scriptContent -match '#UUPDUMP_ERROR:(.+)') {
        Write-Fail "UUP Dump returned an error: $($Matches[1].Trim())"
    }
    $lineCount = ($scriptContent -split "`n").Count
    Write-OK "Script received ($lineCount lines)"

    # ── Step 5 — Create ConvertConfig.ini ─────────────────────────────────────
    Write-Step 5 'Creating ConvertConfig.ini'

    # wim2esd: 0 = WIM (fast, ~5 GB), 1 = ESD (slow, ~3.5 GB)
    $wim2esdValue = if ($Compression -eq 'esd') { '1' } else { '0' }

    $convertConfigContent = @"
[convert]
convert-UUP=1
AutoStart=1
AddUpdates=1
Cleanup=1
ResetBase=0
NetFx3=0
wim2esd=$wim2esdValue
SkipISO=0
SkipWinRE=0
AutoExit=1
"@
    $convertConfigContent | Out-File -FilePath $convertConfigPath -Encoding ASCII -Force
    Write-OK "ConvertConfig.ini created (compression: $Compression)"

    # ── Step 6 — Save build metadata ──────────────────────────────────────────
    Write-Step 6 'Saving build metadata'

    [PSCustomObject]@{
        Timestamp    = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        BuildTitle   = $buildTitle
        BuildUUID    = $buildId
        BuildNumber  = $buildNumber
        Language     = $Lang
        Edition      = $Edition
        Architecture = $Architecture
        Channel      = $Channel
        Compression  = $Compression
        APISource    = $apiUrl
        Aria2Script  = $aria2ScriptUrl
        WorkDir      = $WorkDir
    } | ConvertTo-Json -Depth 5 | Out-File -FilePath $metadataPath -Encoding UTF8 -Force
    Write-OK "Metadata saved: $metadataPath"

    # ── Step 7 — Download UUP files via aria2 ─────────────────────────────────
    Write-Step 7 'Downloading UUP files from Microsoft servers'

    if (-not (Test-Path $aria2Exe)) {
        Write-Fail "aria2c.exe not found: $aria2Exe"
    }

    $aria2LogPath = Join-Path $WorkDir 'aria2_download.log'
    Write-Host '  Starting aria2c... (5-20 minutes depending on connection speed)'
    Write-Host "  Log: $aria2LogPath"
    Write-Host ''

    # Use long-form --dir= and --input-file= instead of short -d/-i to ensure
    # correct quoting on paths that contain spaces.
    # BUG FIX: --file-allocation=falloc can fail on FAT32, network shares, and
    # some NTFS configurations. Use 'none' as a safe cross-environment default;
    # change to 'prealloc' or 'falloc' manually on NTFS for best performance.
    $aria2Args = (
        '--no-conf',
        '--log-level=info',
        "--log=`"$aria2LogPath`"",
        '-x16',
        '-s16',
        '-j5',
        '-c',
        '-R',
        '--file-allocation=none',
        '--enable-http-keep-alive=true',
        '--max-connection-per-server=16',
        '--min-split-size=5M',
        "--dir=`"$uupsDir`"",
        "--input-file=`"$aria2ScriptPath`""
    ) -join ' '

    $proc = Start-Process -FilePath $aria2Exe `
                          -ArgumentList $aria2Args `
                          -WorkingDirectory $WorkDir `
                          -PassThru -Wait -NoNewWindow

    if ($proc.ExitCode -ne 0) {
        Write-Warn "aria2c exited with code $($proc.ExitCode). Check log: $aria2LogPath"
        Write-Warn 'Some files may be missing. Re-run to resume the download (-c flag preserves progress).'
    } else {
        Write-OK 'All UUP files downloaded successfully'
    }

    Write-Host ''
    Write-Host '  --- Download phase complete ---' -ForegroundColor Cyan
    Write-Host "  Build:       $buildTitle"
    Write-Host "  Language:    $Lang"
    Write-Host "  Edition:     $Edition"
    Write-Host "  Directory:   $WorkDir"

    if ($Phase -eq 'Download') {
        Write-Host ''
        Write-Host '  To build the ISO run:' -ForegroundColor Yellow
        Write-Host "  .\Build-Win11ISO.ps1 -Phase Build -WorkDir `"$WorkDir`"" -ForegroundColor White
    }
}

# ═══════════════════════════════════════════════════════════════════════════════
# BUILD PHASE
# ═══════════════════════════════════════════════════════════════════════════════
if ($Phase -in 'All', 'Build') {

    # ── Step 1 — Verify required files are present ───────────────────────────
    Write-Step 1 'Verifying required files'

    if (-not (Test-Path $WorkDir)) {
        Write-Fail "Working directory not found: $WorkDir`n  Run the Download phase first."
    }

    $requiredFiles = @(
        @{ Path = $aria2Exe;          Name = 'aria2c.exe' }
        @{ Path = $sevenZrExe;        Name = '7zr.exe' }
        @{ Path = $converterArchive;  Name = 'uup-converter-wimlib.7z' }
        @{ Path = $convertConfigPath; Name = 'ConvertConfig.ini' }
    )

    $allPresent = $true
    foreach ($f in $requiredFiles) {
        if (Test-Path $f.Path) {
            Write-OK "$($f.Name) ($(Get-HumanSize (Get-Item $f.Path).Length))"
        } else {
            Write-Host "  ERR $($f.Name) not found: $($f.Path)" -ForegroundColor Red
            $allPresent = $false
        }
    }
    if (-not $allPresent) {
        Write-Fail 'Not all required files are present. Ensure the Download phase completed successfully.'
    }

    if (-not (Test-Path $uupsDir)) {
        Write-Fail "UUPs\ directory not found: $uupsDir"
    }

    # @() guarantees an array so .Count is safe under Set-StrictMode
    $uupFiles = @(Get-ChildItem -Path $uupsDir -File -Recurse -ErrorAction SilentlyContinue)
    if ($uupFiles.Count -eq 0) {
        Write-Fail 'UUPs\ directory is empty. Run the Download phase first.'
    }
    $uupTotalSize = ($uupFiles | Measure-Object -Property Length -Sum).Sum
    Write-OK "UUPs: $($uupFiles.Count) files, $(Get-HumanSize $uupTotalSize)"

    # Show metadata when Build follows Download or runs standalone after Download
    if (Test-Path $metadataPath) {
        # BUG FIX: ConvertFrom-Json does not accept -ErrorAction in PS 5.1.
        # Use a try/catch block instead.
        $meta = $null
        try { $meta = Get-Content $metadataPath -Raw | ConvertFrom-Json } catch { }
        if ($null -ne $meta) {
            Write-Host ''
            Write-Host '  Build information:' -ForegroundColor White
            Write-Host "    Build:    $($meta.BuildTitle)"
            Write-Host "    Language: $($meta.Language)"
            Write-Host "    Edition:  $($meta.Edition)"
        }
    }

    # ── Step 2 — Extract converter archive ────────────────────────────────────
    Write-Step 2 'Extracting converter (uup-converter-wimlib.7z)'

    if (Test-Path $convertCmdPath) {
        Write-OK 'convert-UUP.cmd already exists, skipping extraction'
    } else {
        Write-Host "  Extracting to: $WorkDir"
        $p = Start-Process -FilePath $sevenZrExe `
                           -ArgumentList "x `"$converterArchive`" -o`"$WorkDir`" -y" `
                           -WorkingDirectory $WorkDir `
                           -PassThru -Wait -NoNewWindow
        if ($p.ExitCode -ne 0) {
            Write-Fail "7zr.exe failed with exit code $($p.ExitCode)"
        }
        Write-OK 'Converter extracted'

        # convert-UUP.cmd may be inside a sub-folder — copy it to WorkDir root
        if (-not (Test-Path $convertCmdPath)) {
            $found = @(Get-ChildItem -Path $WorkDir -Filter 'convert-UUP.cmd' `
                                     -Recurse -ErrorAction SilentlyContinue)
            if ($found.Count -gt 0) {
                Copy-Item $found[0].FullName $convertCmdPath -Force
                Write-OK "convert-UUP.cmd copied from: $($found[0].FullName)"
            } else {
                Write-Fail 'convert-UUP.cmd not found after extraction. Archive may be corrupted.'
            }
        }
    }
    Write-OK "convert-UUP.cmd: $convertCmdPath"

    # ── Step 3 — Apply ConvertConfig.ini settings ─────────────────────────────
    Write-Step 3 'Applying ConvertConfig.ini settings'

    $cfg = Get-Content $convertConfigPath -Raw

    # Synchronise wim2esd with the -Compression parameter.
    # If Build is run standalone the stored value may not match the current flag.
    if ($Compression -eq 'esd') {
        $cfg = $cfg -replace 'wim2esd=0', 'wim2esd=1'
        Write-OK 'Compression: ESD (wim2esd=1)'
    } else {
        $cfg = $cfg -replace 'wim2esd=1', 'wim2esd=0'
        Write-OK 'Compression: WIM (wim2esd=0)'
    }

    $cfg | Out-File -FilePath $convertConfigPath -Encoding ASCII -Force

    Write-Host ''
    Write-Host '  Active parameters:' -ForegroundColor White
    $cfg -split "`n" | Where-Object { $_ -match '^\s*[^;#\[]\S+=.+' } | ForEach-Object {
        Write-Host "    $($_.Trim())" -ForegroundColor Gray
    }

    # ── Step 4 — Run convert-UUP.cmd ──────────────────────────────────────────
    Write-Step 4 'Building ISO image'

    Write-Host "  Compression: $Compression"
    Write-Host ''
    Write-Host '  This will take 10-40 minutes depending on system performance.' -ForegroundColor Yellow
    Write-Host '  Do not close this window!' -ForegroundColor Yellow
    Write-Host ''

    $buildStart = Get-Date

    # Converter runs in its own window where the detailed conversion log is visible
    $convertProc = Start-Process -FilePath 'cmd.exe' `
                                 -ArgumentList "/c `"$convertCmdPath`"" `
                                 -WorkingDirectory $WorkDir `
                                 -PassThru -Wait

    # BUG FIX (original): "{0:mm}:{1:ss}" -f $elapsed, $elapsed passes $elapsed
    # twice and formats minutes/seconds fields independently, which is wrong for
    # TimeSpan values >= 1 hour.  Use ToString() with escape characters instead.
    $elapsed    = (Get-Date) - $buildStart
    $elapsedStr = $elapsed.ToString('hh\:mm\:ss')

    Write-Host ''
    Write-Host "  Build time: $elapsedStr"

    if ($convertProc.ExitCode -ne 0) {
        Write-Warn "convert-UUP.cmd exited with code $($convertProc.ExitCode). Review the output above."
    } else {
        Write-OK 'Conversion completed successfully'
    }

    # ── Step 5 — Locate, verify, and optionally move the ISO ──────────────────
    Write-Step 5 'Locating and verifying ISO'

    # @() ensures .Count is valid under Set-StrictMode for 0 or 1 result
    $isoFiles = @(Get-ChildItem -Path $WorkDir -Filter '*.iso' -File |
                  Sort-Object LastWriteTime -Descending)

    if ($isoFiles.Count -eq 0) {
        Write-Warn "No ISO file found in: $WorkDir"
        Write-Warn 'Possible causes:'
        Write-Warn '  1. Conversion error (check convert-UUP.cmd output)'
        Write-Warn '  2. SkipISO=1 is set in ConvertConfig.ini'
        Write-Warn '  3. ISO was written to a different location'
    } else {
        $isoFile = $isoFiles[0]
        Write-OK "ISO found: $($isoFile.Name)"
        Write-Host "  Path:    $($isoFile.FullName)"
        Write-Host "  Size:    $(Get-HumanSize $isoFile.Length)"
        Write-Host "  Created: $($isoFile.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))"

        Write-Host '  Computing SHA-256...' -NoNewline
        $isoHash = Get-SHA256 $isoFile.FullName
        Write-Host ' done.' -ForegroundColor Green
        Write-Host "  SHA-256: $isoHash" -ForegroundColor Cyan

        # Save checksum alongside the ISO
        $hashFilePath = $isoFile.FullName + '.sha256'
        "$isoHash  $($isoFile.Name)" | Out-File $hashFilePath -Encoding ASCII -Force
        Write-OK "SHA-256 saved: $($isoFile.Name).sha256"

        # Move ISO if OutputISO is specified and differs from WorkDir
        if ($OutputISO -ne '' -and $OutputISO -ne $WorkDir) {
            if (-not (Test-Path $OutputISO)) {
                New-Item -ItemType Directory -Path $OutputISO -Force | Out-Null
            }
            $destIso = Join-Path $OutputISO $isoFile.Name
            Write-Host "  Moving ISO -> $destIso"
            Move-Item -Path $isoFile.FullName -Destination $destIso -Force
            Move-Item -Path $hashFilePath -Destination ($destIso + '.sha256') -Force -ErrorAction SilentlyContinue
            Write-OK "ISO moved: $destIso"
            $finalIsoPath = $destIso
        } else {
            $finalIsoPath = $isoFile.FullName
        }
    }

    # ── Step 6 — Clean up temporary files ─────────────────────────────────────
    Write-Step 6 'Cleaning up temporary files'

    if (-not $KeepUUPs) {
        if (Test-Path $uupsDir) {
            # Re-measure: the converter's Cleanup=1 option may have already removed some files
            $remainBytes = (Get-ChildItem -Path $uupsDir -File -Recurse -ErrorAction SilentlyContinue |
                            Measure-Object -Property Length -Sum).Sum
            $remainBytes = if ($null -eq $remainBytes) { 0L } else { [long]$remainBytes }
            Write-Host "  Removing UUPs\ ($(Get-HumanSize $remainBytes))..."
            Remove-Item -Path $uupsDir -Recurse -Force -ErrorAction SilentlyContinue
            if (-not (Test-Path $uupsDir)) {
                Write-OK 'UUPs\ directory removed'
            } else {
                Write-Warn 'Could not fully remove UUPs\ (files may be locked)'
            }
        }
    } else {
        Write-OK 'UUPs\ directory preserved (-KeepUUPs)'
    }

    # Remove intermediate .wim files the converter may have left behind
    @(Get-ChildItem -Path $WorkDir -Filter '*.wim' -File -ErrorAction SilentlyContinue) |
        Where-Object { $_.Name -notmatch 'install' } |
        ForEach-Object {
            Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue
            Write-OK "Removed intermediate file: $($_.Name)"
        }
}

# ═══════════════════════════════════════════════════════════════════════════════
# FINAL SUMMARY
# ═══════════════════════════════════════════════════════════════════════════════
Write-Host ''
Write-Host '=================================================================' -ForegroundColor Cyan
Write-Host '  COMPLETE' -ForegroundColor Cyan
Write-Host '=================================================================' -ForegroundColor Cyan

if (Test-Path $metadataPath) {
    # BUG FIX: ConvertFrom-Json does not accept -ErrorAction in PS 5.1.
    $metaSummary = $null
    try { $metaSummary = Get-Content $metadataPath -Raw | ConvertFrom-Json } catch { }
    if ($null -ne $metaSummary) {
        Write-Host "  Build:    $($metaSummary.BuildTitle)"
        Write-Host "  Language: $($metaSummary.Language)"
        Write-Host "  Edition:  $($metaSummary.Edition)"
    }
}
Write-Host "  Phase:    $Phase"
Write-Host "  WorkDir:  $WorkDir"

if ($null -ne $finalIsoPath -and (Test-Path $finalIsoPath)) {
    Write-Host ''
    Write-Host "  ISO:      $finalIsoPath" -ForegroundColor Green
    Write-Host "  SHA-256:  $isoHash"
    Write-Host "  Size:     $(Get-HumanSize (Get-Item $finalIsoPath).Length)"
    Write-Host ''
    Write-Host '  Recommended next steps:' -ForegroundColor Yellow
    Write-Host '    1. Test the ISO in a VM (Hyper-V / VirtualBox / VMware)'
    Write-Host '    2. Bootable USB: Rufus (https://rufus.ie) — GPT + UEFI'
    Write-Host '    3. Keep the SHA-256 checksum for future integrity verification'
}

Write-Host ''
