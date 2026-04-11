#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Atlas-recommended silent AMD driver installation and configuration.

.DESCRIPTION
    Automates the full AMD post-install workflow described in the AtlasOS docs:
      1.  Detects the installed AMD GPU via CIM/WMI
      2.  Resolves the latest WHQL driver URL by scraping the AMD release page
      3.  Downloads the driver package (with caching)
      4.  Extracts with 7-Zip
      5.  Strips bloat from the Packages folder; keeps only:
            AMD Display Driver, AMD Settings (+ optional audio components)
      6.  Clears Scheduled Task manifests with valid empty stubs
      7.  Installs silently via Setup.exe -INSTALL (AMD official CLI)
      8.  Writes Radeon Software settings to the interactive user's registry
            hive (HKU\<SID>\...) -- NOT to the SYSTEM hive via elevated HKCU
      9.  Disables Multiplane Overlay (MPO)
     10.  Disables AMD residual background services
     11.  Forces P-State 0 (optional, -ForcePState0)

.NOTES
    What this script CANNOT automate:
      - Monitor resolution and refresh rate (hardware-specific)
      - Digital vibrance / colour depth (monitor-dependent)
      - FreeSync enable/disable (user preference)
      - DDU clean uninstall in Safe Mode (requires manual reboot cycle)
      - AMD Cleanup Utility (run before this script for cleanest result)

    Registry notes:
      Radeon Software reads settings from HKCU of the interactive (logged-in)
      user. Because this script runs elevated, all Radeon settings are written
      to HKU\<interactive-user-SID>\Software\AMD\CN via a temporary PSDrive.
      Falls back to current HKCU if the SID cannot be resolved.

    References:
      https://docs.atlasos.net/post-install/drivers/amd/
      https://drivers.amd.com/relnotes/command-line-installation.pdf
      https://github.com/GSDragoon/RadeonSoftwareSlimmer

.PARAMETER DriverUrl
    Full URL or local filesystem path to an AMD Adrenalin .exe installer.
    If omitted the script scrapes the AMD release-notes page to find the URL.
    Use this parameter when auto-detection fails or the file is pre-downloaded.

.PARAMETER WorkDir
    Working directory for downloads and extraction.  Default: C:\AmdInstall

.PARAMETER IncludeAudio
    Retain AMD audio packages (HDMI Audio, Audio CoProcessor, Streaming Audio).
    Required when your monitor outputs sound over HDMI or DisplayPort.

.PARAMETER KeepHdaBus
    Keep the High Definition Audio Bus display-driver component.
    Implied automatically when -IncludeAudio is set.

.PARAMETER KeepVrr
    Do NOT stop or disable AMD External Events Utility.
    Required for FreeSync / Adaptive Sync / VRR operation.

.PARAMETER ForcePState0
    Force the GPU to stay at P-State 0 (maximum clocks) at all times.
    Not recommended for laptops or systems with inadequate cooling.

.PARAMETER DryRun
    Print what would happen without downloading or installing anything.
    GPU detection still runs to show hardware info.

.EXAMPLE
    .\Install-AmdDriver.ps1

.EXAMPLE
    .\Install-AmdDriver.ps1 -IncludeAudio

.EXAMPLE
    .\Install-AmdDriver.ps1 -KeepVrr -ForcePState0

.EXAMPLE
    .\Install-AmdDriver.ps1 -DryRun

.EXAMPLE
    .\Install-AmdDriver.ps1 -DriverUrl "C:\Downloads\whql-amd-software-adrenalin-edition-26.3.1-win11-a.exe"

.EXAMPLE
    .\Install-AmdDriver.ps1 -DriverUrl "https://drivers.amd.com/drivers/whql-amd-software-adrenalin-edition-26.3.1-win11-a.exe"
#>

[CmdletBinding()]
param(
    [string]$DriverUrl    = '',
    [string]$WorkDir      = 'C:\AmdInstall',
    [switch]$IncludeAudio,
    [switch]$KeepHdaBus,
    [switch]$KeepVrr,
    [switch]$ForcePState0,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# =============================================================================
#  LOGGING
#  NOTE: WorkDir is created at the top of Main() before any Write-* calls,
#  so Append-Log never silently fails on a missing directory.
# =============================================================================
$Script:LogFile = Join-Path $WorkDir 'amd-install.log'

function Write-Step([string]$Text) {
    Write-Host "`n[*] $Text" -ForegroundColor Cyan
    Append-Log "[STEP] $Text"
}
function Write-OK([string]$Text) {
    Write-Host "  [OK]   $Text" -ForegroundColor Green
    Append-Log "[OK]   $Text"
}
function Write-Warn([string]$Text) {
    Write-Host "  [...] $Text" -ForegroundColor Yellow
    Append-Log "[WARN] $Text"
}
function Write-Fail([string]$Text) {
    Write-Host "  [FAIL] $Text" -ForegroundColor Red
    Append-Log "[FAIL] $Text"
}
function Append-Log([string]$Text) {
    $line = "$(Get-Date -Format 'HH:mm:ss') $Text"
    try { Add-Content -Path $Script:LogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue } catch {}
}

# =============================================================================
#  HELPER: File download with retry (WebClient -- PS5 compatible)
# =============================================================================
function Save-File {
    param(
        [string]$Url,
        [string]$Destination,
        [int]   $Retries = 3
    )
    $fileName = Split-Path $Url -Leaf
    Write-Warn "Downloading: $fileName"
    for ($attempt = 1; $attempt -le $Retries; $attempt++) {
        try {
            $wc = New-Object System.Net.WebClient
            $wc.Headers.Add('User-Agent', 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)')
            $wc.DownloadFile($Url, $Destination)
            $size = (Get-Item $Destination -ErrorAction Stop).Length
            if ($size -lt 1) { throw 'Downloaded file is empty.' }
            Write-OK "Saved ($([math]::Round($size / 1MB, 1)) MB): $fileName"
            return
        } catch {
            Write-Warn "Attempt $attempt/$Retries failed: $_"
            if (Test-Path $Destination) { Remove-Item $Destination -Force -ErrorAction SilentlyContinue }
            if ($attempt -lt $Retries) { Start-Sleep -Seconds 3 }
        }
    }
    throw "Failed to download after $Retries attempts: $Url"
}

# =============================================================================
#  HELPER: Find or download 7-Zip (7za.exe standalone if not installed)
# =============================================================================
function Get-SevenZip {
    foreach ($candidate in @(
        "$env:ProgramFiles\7-Zip\7z.exe",
        "${env:ProgramFiles(x86)}\7-Zip\7z.exe"
    )) {
        if (Test-Path $candidate) { Write-OK "7-Zip found: $candidate"; return $candidate }
    }
    $inPath = Get-Command '7z' -ErrorAction SilentlyContinue
    if ($inPath) { return $inPath.Source }

    Write-Warn '7-Zip not found -- downloading 7za.exe standalone...'
    $dir    = Join-Path $WorkDir '7zip'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $7zaExe  = Join-Path $dir '7za.exe'
    if (-not (Test-Path $7zaExe)) {
        $7zrExe  = Join-Path $dir '7zr.exe'
        $7zExtra = Join-Path $dir '7z-extra.7z'
        Save-File -Url 'https://www.7-zip.org/a/7zr.exe'         -Destination $7zrExe
        Save-File -Url 'https://www.7-zip.org/a/7z2409-extra.7z' -Destination $7zExtra
        & $7zrExe x $7zExtra "-o$dir" -y | Out-Null
        $found = Get-ChildItem -Path $dir -Filter '7za.exe' -Recurse -ErrorAction SilentlyContinue |
                 Select-Object -First 1
        if (-not $found) { throw '7za.exe not found after extraction.' }
        if ($found.FullName -ne $7zaExe) { Copy-Item $found.FullName $7zaExe -Force }
    }
    Write-OK "7za.exe ready: $7zaExe"
    return $7zaExe
}

# =============================================================================
#  HELPER: Resolve SID of the interactive (console) user
#
#  When running elevated the process token belongs to the elevated Admin account,
#  so HKCU maps to the Admin/SYSTEM hive, not the logged-in user's hive.
#  We get the logged-in user from Win32_ComputerSystem.UserName and resolve
#  their SID via NTAccount.Translate() so we can write to HKU\<SID>\...
# =============================================================================
function Get-ConsoleUserSid {
    try {
        $cs       = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
        $userName = $cs.UserName       # format: "DOMAIN\user" or "COMPUTER\user"
        if ([string]::IsNullOrEmpty($userName)) { return $null }

        $ntAcc = [System.Security.Principal.NTAccount]$userName
        $sid   = $ntAcc.Translate([System.Security.Principal.SecurityIdentifier]).Value
        Write-OK "Console user : $userName (SID: $sid)"
        return $sid
    } catch {
        Write-Warn "Could not resolve console user SID: $_ -- will write to current HKCU."
        return $null
    }
}

# =============================================================================
#  STEP 1: Detect installed AMD GPU
# =============================================================================
function Get-AmdGpu {
    Write-Step 'Detecting AMD GPU'

    $gpus = Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop |
            Where-Object { $_.Name -match 'AMD|Radeon|ATI' -or
                           $_.AdapterCompatibility -match 'AMD|ATI' }

    if (-not $gpus) {
        throw 'No AMD GPU detected. Verify the GPU is installed and visible in Device Manager.'
    }

    # Prefer discrete GPU (highest VRAM); coalesce $null AdapterRAM to 0L
    $gpu = $gpus |
           Sort-Object -Property { if ($null -ne $_.AdapterRAM) { [long]$_.AdapterRAM } else { 0L } } -Descending |
           Select-Object -First 1

    Write-OK "GPU name      : $($gpu.Name)"

    $ramDisplay = if ($null -ne $gpu.AdapterRAM -and $gpu.AdapterRAM -gt 0) {
        "$([math]::Round($gpu.AdapterRAM / 1GB, 1)) GB"
    } else { 'unknown' }
    Write-OK "Video memory  : $ramDisplay"

    # FIX: null-coalescing ?? is PS7+ syntax only; use if/else for PS5 compat
    $installedVer = if ($gpu.DriverVersion) { [string]$gpu.DriverVersion } else { '0.0.0.0' }
    Write-OK "Driver version: $installedVer"

    # FIX: IsLaptop detection uses chassis type (reliable) rather than GPU name
    # Chassis types: 8=Portable, 9=Laptop, 10=Notebook, 11=HandHeld, 12=Docking,
    #                14=SubNotebook, 18=ExpansionChassis, 21=Tablet
    $isNotebook = $false
    try {
        $chassis    = Get-CimInstance Win32_SystemEnclosure -ErrorAction SilentlyContinue |
                      Select-Object -ExpandProperty ChassisTypes -ErrorAction SilentlyContinue
        $isNotebook = [bool]($chassis -and ($chassis | Where-Object { $_ -in @(8,9,10,11,12,14,18,21) }))
    } catch {}

    $isLaptop = $isNotebook -or
                ($gpu.Name -match '\bMobile\b|\bLaptop\b' -and $gpu.Name -match 'Radeon')

    return [PSCustomObject]@{
        Name          = $gpu.Name
        DriverVersion = $installedVer
        IsLaptop      = [bool]$isLaptop
    }
}

# =============================================================================
#  STEP 2: Resolve latest AMD WHQL driver download URL
#
#  AMD does not expose a stable machine-readable JSON API for driver URLs.
#
#  Method 1 (primary): Scrape AMD's release-notes index page which lists all
#  releases with direct .exe download links hosted on drivers.amd.com.
#  This is the same page a user would visit manually.
#
#  Method 2 (fallback): Parse the Guru3D RSS feed for the latest Adrenalin
#  announcement and derive the canonical CDN filename from the version number.
#
#  If both fail the script throws a descriptive error with manual instructions.
# =============================================================================
function Get-LatestAmdDriverUrl {
    param([bool]$IsLaptop)

    Write-Step 'Resolving latest AMD WHQL driver URL'

    # ---- Method 1: AMD release-notes index page (HTML scrape) ---------------
    $releaseIndexUrl = 'https://www.amd.com/en/support/kb/release-notes/'
    try {
        Write-Warn 'Fetching AMD release notes page...'
        $wc = New-Object System.Net.WebClient
        $wc.Headers.Add('User-Agent', 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)')
        $html = $wc.DownloadString($releaseIndexUrl)

        # Extract href links to drivers.amd.com WHQL .exe files
        $rxMatches = [regex]::Matches(
            $html,
            'href="(https://drivers\.amd\.com/drivers/[^"]*whql[^"]*\.exe)"',
            [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
        )

        if ($rxMatches.Count -gt 0) {
            # Page is ordered newest-first; skip legacy (vega/polaris) for modern GPUs
            $chosen = $null
            foreach ($m in $rxMatches) {
                $url = $m.Groups[1].Value
                if ($url -notmatch 'vega|polaris|legacy|win7|win8') {
                    $chosen = $url; break
                }
            }
            if (-not $chosen) { $chosen = $rxMatches[0].Groups[1].Value }

            $verMatch = [regex]::Match($chosen, 'adrenalin-edition-([\d.]+)-')
            $version  = if ($verMatch.Success) { $verMatch.Groups[1].Value } else { 'unknown' }

            Write-OK "Found via AMD release page: v$version"
            Write-OK "URL: $chosen"
            return [PSCustomObject]@{ Version = $version; Url = $chosen }
        }
        Write-Warn 'No WHQL .exe links found on AMD release page -- trying fallback...'
    } catch {
        Write-Warn "AMD release page scrape failed: $_ -- trying fallback..."
    }

    # ---- Method 2: Guru3D RSS (stable secondary source) ---------------------
    try {
        Write-Warn 'Fetching Guru3D RSS feed for latest AMD driver version...'
        $wc2    = New-Object System.Net.WebClient
        $wc2.Headers.Add('User-Agent', 'AmdInstaller/1.0')
        $rssXml = [xml]$wc2.DownloadString('https://www.guru3d.com/rss/category/article/download')

        $driverItem = $rssXml.rss.channel.item |
                      Where-Object { $_.title -match 'AMD.*(Adrenalin).*(WHQL|Download)' } |
                      Select-Object -First 1

        if ($driverItem) {
            $verMatch = [regex]::Match($driverItem.title, '(\d+\.\d+(?:\.\d+)?)\s+WHQL')
            if ($verMatch.Success) {
                $version  = $verMatch.Groups[1].Value
                $fileName = "whql-amd-software-adrenalin-edition-$version-win11-a.exe"
                $url      = "https://drivers.amd.com/drivers/$fileName"
                Write-OK "Derived from Guru3D RSS: v$version"
                Write-OK "URL (pattern-derived): $url"
                Write-Warn 'Note: URL derived from version pattern. If download fails, use -DriverUrl manually.'
                return [PSCustomObject]@{ Version = $version; Url = $url }
            }
        }
        Write-Warn 'Could not extract version from Guru3D RSS.'
    } catch {
        Write-Warn "Guru3D RSS fallback failed: $_"
    }

    # ---- Both methods failed ------------------------------------------------
    throw @"
Could not automatically determine the AMD driver download URL.

Please visit:  https://www.amd.com/en/support
  1. Select your GPU model and OS (Windows 10 & 11 64-bit)
  2. Download the latest WHQL driver .exe
  3. Re-run this script with:
       -DriverUrl "C:\Path\To\whql-amd-software-adrenalin-edition-XX.X.X-winXX-x.exe"
"@
}

# =============================================================================
#  STEP 3: Download driver package
# =============================================================================
function Get-DriverPackage {
    param([string]$Url)

    # FIX: detect local path without triggering wildcard expansion on URLs
    # (Test-Path on a URL string with '?' or '&' can expand wildcards on PS5)
    $isLocalPath = $Url -notmatch '^https?://'
    if ($isLocalPath) {
        if (Test-Path -LiteralPath $Url) {
            Write-OK "Using local installer: $Url"
            return $Url
        }
        throw "Local path specified but file not found: $Url"
    }

    $fileName = Split-Path $Url -Leaf
    $destPath = Join-Path $WorkDir $fileName

    if (Test-Path $destPath) {
        $existing = (Get-Item $destPath).Length
        # AMD installers are ~700-950 MB; treat anything >200 MB as a valid cached copy
        if ($existing -gt ([long]200 * 1MB)) {
            Write-OK "Driver already cached: $fileName ($([math]::Round($existing / 1MB, 0)) MB)"
            return $destPath
        }
        Write-Warn "Cached file too small ($existing bytes) -- re-downloading."
        Remove-Item $destPath -Force
    }

    Save-File -Url $Url -Destination $destPath -Retries 3
    return $destPath
}

# =============================================================================
#  STEP 4: Extract driver package with 7-Zip
#
#  AMD Adrenalin installers are 7-Zip SFX (self-extracting) archives.
#  After extraction the layout is:
#    <ExtractDir>\
#      Setup.exe     <- AMD CLI installer (Setup.exe -INSTALL)
#      Packages\     <- component sub-folders (bloat lives here)
#      Config\       <- installer configuration and manifests
# =============================================================================
function Expand-DriverPackage {
    param(
        [string]$ExePath,
        [string]$SevenZip
    )
    Write-Step 'Extracting AMD driver package'

    $extractDir = Join-Path $WorkDir 'DriverExtracted'
    if (Test-Path $extractDir) {
        Write-Warn "Removing previous extraction: $extractDir"
        Remove-Item $extractDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    Write-Warn 'Extracting (this may take a minute)...'
    $proc = Start-Process -FilePath $SevenZip `
        -ArgumentList "x `"$ExePath`" -o`"$extractDir`" -y" `
        -NoNewWindow -PassThru -Wait
    if ($proc.ExitCode -ne 0) {
        throw "7-Zip extraction failed with exit code $($proc.ExitCode)."
    }

    # Setup.exe may be one level deeper in some SFX variants
    $setupExe = Join-Path $extractDir 'Setup.exe'
    if (-not (Test-Path $setupExe)) {
        $nested = Get-ChildItem -LiteralPath $extractDir -Filter 'Setup.exe' -Recurse -ErrorAction SilentlyContinue |
                  Select-Object -First 1
        if ($nested) {
            Write-Warn "Setup.exe found in sub-folder: $($nested.DirectoryName)"
            $extractDir = $nested.DirectoryName
        } else {
            throw "Setup.exe not found after extraction. The installer format may have changed."
        }
    }

    # Warn (non-fatal) if Packages\ is absent -- bloat removal will be a no-op
    $pkgDir = Join-Path $extractDir 'Packages'
    if (-not (Test-Path $pkgDir)) {
        Write-Warn "Packages\ not found after extraction -- bloat removal will be skipped."
    }

    Write-OK "Extracted to: $extractDir"
    return $extractDir
}

# =============================================================================
#  STEP 5: Strip bloat from Packages folder + sanitise task manifests
#
#  AtlasOS recommendation (mirrors RadeonSoftwareSlimmer Pre-Install tab):
#    KEEP: AMD Display Driver, AMD Settings (required for Radeon Software UI)
#    KEEP (if -IncludeAudio): AMD audio-related packages
#    REMOVE: everything else (ReLive/DVR, Link, AUEP, WVR, Branding, etc.)
#
#  Scheduled task manifest files are overwritten with valid empty stubs:
#    .xml  -> "<?xml version="1.0"?><Tasks/>"
#    .json -> "[]"
#  FIX: blank files cause AMD installer XML/JSON parse errors at runtime.
#
#  DDC (Display Driver Components) JSON patching is NOT attempted because AMD's
#  Config files use a different schema than assumed in the original code, and
#  the manipulation of PSObject.Properties[].Value is broken on PS5.
#  Post-install service disabling (Step 9) achieves equivalent results safely.
# =============================================================================
function Remove-InstallerBloat {
    param(
        [string]$ExtractDir,
        [bool]  $IncludeAudio,
        [bool]  $KeepHdaBus
    )
    Write-Step 'Stripping installer bloat (packages + scheduled task manifests)'

    $packagesDir = Join-Path $ExtractDir 'Packages'
    if (-not (Test-Path $packagesDir)) {
        Write-Warn "Packages\ not found -- skipping bloat removal."
        return
    }

    # ---- Build the keep-list ------------------------------------------------
    # FIX: use HashSet with OrdinalIgnoreCase for O(1) case-insensitive lookup
    $keepPatterns = [System.Collections.Generic.HashSet[string]](
        [StringComparer]::OrdinalIgnoreCase
    )
    # Core packages -- always kept
    foreach ($p in @('AMD Display Driver', 'AMD Settings', 'CN', 'Display', 'CCC')) {
        [void]$keepPatterns.Add($p)
    }
    if ($IncludeAudio) {
        foreach ($p in @(
            'AMD Audio CoProcessor Bus Driver', 'AMD Audio filter driver',
            'AMD HDMI Audio driver', 'AMD High-Definition Audio Controller',
            'AMD Streaming Audio Filter Driver',
            'AMDSAFD', 'AMDACP', 'AMDHDAudio', 'AMDAudio', 'HDAudio', 'Audio'
        )) { [void]$keepPatterns.Add($p) }
        Write-Warn 'Audio packages will be kept (-IncludeAudio).'
    }

    # ---- Remove unwanted package sub-folders --------------------------------
    $removed = 0
    $kept    = 0

    Get-ChildItem -LiteralPath $packagesDir -Directory -ErrorAction SilentlyContinue |
    ForEach-Object {
        $folderName  = $_.Name
        $displayName = $folderName

        # Read human-readable name from PackageInfo.json if present
        $pkgInfoPath = Join-Path $_.FullName 'PackageInfo.json'
        if (Test-Path $pkgInfoPath) {
            try {
                $pkgInfo = Get-Content $pkgInfoPath -Raw -ErrorAction Stop | ConvertFrom-Json
                if ($pkgInfo.PSObject.Properties['name'] -and $pkgInfo.name) {
                    $displayName = $pkgInfo.name
                }
            } catch {}
        }

        $shouldKeep = $false
        foreach ($pattern in $keepPatterns) {
            if ($displayName -like "*$pattern*" -or $folderName -like "*$pattern*") {
                $shouldKeep = $true; break
            }
        }

        if ($shouldKeep) {
            Write-OK "  Kept   : $displayName"
            $kept++
        } else {
            Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
            Write-Warn "  Removed: $displayName"
            $removed++
        }
    }
    Write-OK "Packages: kept $kept, removed $removed."

    # ---- Sanitise Scheduled Task manifest files -----------------------------
    $configDir = Join-Path $ExtractDir 'Config'
    if (Test-Path $configDir) {
        Get-ChildItem -LiteralPath $configDir -Recurse -ErrorAction SilentlyContinue |
        Where-Object {
            $_.Name -match 'ScheduledTask|StartCN|StartDVR|task' -and
            # FIX: use -in with .ToLower() -- reliable on PS5, no wildcard issues
            $_.Extension.ToLower() -in @('.xml', '.json', '.cfg')
        } |
        ForEach-Object {
            # FIX: write a valid minimal document, NOT an empty string.
            # An empty file causes the AMD installer's XML/JSON parser to abort.
            $stub = if ($_.Extension.ToLower() -eq '.xml') {
                '<?xml version="1.0" encoding="UTF-8"?><Tasks/>'
            } else {
                '[]'
            }
            Set-Content -LiteralPath $_.FullName -Value $stub -Encoding UTF8 -Force -ErrorAction SilentlyContinue
            Write-Warn "  Cleared task manifest: $($_.Name)"
        }
    }

    Write-OK 'Bloat removal complete.'
}

# =============================================================================
#  STEP 6: Silent install via AMD CLI
#
#  Official AMD command:  Setup.exe -INSTALL
#  Accepted EULA automatically, no UI or dialogs shown.
#  Ref: https://drivers.amd.com/relnotes/command-line-installation.pdf
#
#  Process exit codes:
#    0    = All packages installed successfully (no reboot needed)
#    1    = One or more packages failed
#    2    = Packages failed AND reboot required
#    3010 = Success AND reboot required (standard Windows Installer MSI code)
#
#  FIX: exit code 3 removed -- that is a per-package ErrorCode in the log file,
#       not a Setup.exe process exit code.  Added 3010 (real "success+reboot").
# =============================================================================
function Install-AmdDriver {
    param([string]$ExtractDir)
    Write-Step 'Installing AMD driver silently'

    $setupExe = Join-Path $ExtractDir 'Setup.exe'
    if (-not (Test-Path $setupExe)) {
        throw "Setup.exe not found in: $ExtractDir"
    }

    $logPath = Join-Path $WorkDir 'amd-setup-result.log'
    Write-Warn "Running: Setup.exe -INSTALL -LOG `"$logPath`""
    Write-Warn 'This may take several minutes. Display may flicker briefly...'

    # FIX: added -NoNewWindow so the installer runs without a visible new console
    $proc = Start-Process -FilePath $setupExe `
        -ArgumentList "-INSTALL -LOG `"$logPath`"" `
        -NoNewWindow -PassThru -Wait

    switch ($proc.ExitCode) {
        0    { Write-OK 'AMD driver installed successfully (exit code 0).' }
        3010 { Write-OK 'AMD driver installed. Reboot required (exit code 3010).' }
        1 {
            Write-Warn 'Setup.exe exit code 1: one or more packages failed to install.'
            if (Test-Path $logPath) {
                $logContent = Get-Content $logPath -Raw -ErrorAction SilentlyContinue
                if ($logContent) { Write-Warn "Install log:`n$logContent" }
            }
        }
        2 {
            Write-Warn 'Setup.exe exit code 2: packages failed, reboot required.'
            if (Test-Path $logPath) {
                $logContent = Get-Content $logPath -Raw -ErrorAction SilentlyContinue
                if ($logContent) { Write-Warn "Install log:`n$logContent" }
            }
        }
        default {
            Write-Warn "Setup.exe exited with unexpected code $($proc.ExitCode). Verify in Device Manager."
        }
    }
}

# =============================================================================
#  STEP 7: Disable Multiplane Overlay (MPO)
#
#  Fixes: stutter, black screen on alt-tab, desktop app flickering with video.
#  Source: AtlasOS AMD driver page.
# =============================================================================
function Disable-MultiplaneOverlay {
    Write-Step 'Disabling Multiplane Overlay (MPO)'
    $regPath = 'HKLM:\SOFTWARE\Microsoft\Windows\Dwm'
    Set-ItemProperty -Path $regPath -Name 'OverlayTestMode' -Value 5 -Type DWord -Force
    Write-OK 'MPO disabled (OverlayTestMode = 5).'
}

# =============================================================================
#  STEP 8: Apply Radeon Software graphics settings via registry
#
#  Radeon Software reads user settings from:
#    HKCU:\Software\AMD\CN   (logged-in user's hive)
#
#  CRITICAL FIX: This script runs elevated (Admin token).  In an elevated
#  session HKCU maps to the Administrator/SYSTEM hive, NOT the interactive
#  user's hive.  Radeon Software will never read keys written there.
#
#  Solution: resolve the interactive user's SID and write to
#    HKU\<SID>\Software\AMD\CN
#  via a temporary PSDrive mounted on HKEY_USERS.
#  Falls back to current HKCU if the SID could not be resolved earlier.
#
#  Settings (AtlasOS Graphics tab):
#    Wait for Vertical Refresh = Always Off   -> VSyncControl        = 0
#    Texture Filtering Quality = Performance  -> TextureFilterQuality = 0
#    Tessellation Mode = Override             -> TessellationMode    = 2
#    Max Tessellation Level = Off             -> MaxTessLevel        = 0
#  Settings (AtlasOS Display tab):
#    GPU Scaling = Off                        -> GPUScalingEnable    = 0
# =============================================================================
function Set-RadeonSoftwareSettings {
    param([string]$ConsoleUserSid)
    Write-Step 'Applying Radeon Software settings (user registry hive)'

    # ---- Resolve registry root ----------------------------------------------
    $hivePath = 'HKCU:\Software\AMD\CN'

    if (-not [string]::IsNullOrEmpty($ConsoleUserSid)) {
        # Mount HKU: PSDrive if not already present
        if (-not (Get-PSDrive -Name 'HKU' -ErrorAction SilentlyContinue)) {
            New-PSDrive -Name 'HKU' -PSProvider Registry -Root 'HKEY_USERS' -Scope Script -ErrorAction Stop | Out-Null
            Write-OK 'Mounted HKU: PSDrive.'
        }
        $hivePath = "HKU:\$ConsoleUserSid\Software\AMD\CN"
        Write-OK "Target hive: $hivePath"
    } else {
        Write-Warn "SID unknown -- writing to current HKCU (may not apply to correct user)."
    }

    # Ensure the full key path exists (New-Item -Force creates intermediate keys)
    if (-not (Test-Path $hivePath)) {
        New-Item -Path $hivePath -Force -ErrorAction SilentlyContinue | Out-Null
        Write-Warn "Created key: $hivePath"
    }

    # ---- Write settings -----------------------------------------------------
    $settings = @(
        @{ Name = 'VSyncControl';         Value = 0; Desc = 'Wait for Vertical Refresh = Always Off' }
        @{ Name = 'TextureFilterQuality'; Value = 0; Desc = 'Texture Filtering Quality = Performance' }
        @{ Name = 'TessellationMode';     Value = 2; Desc = 'Tessellation Mode = Override application settings' }
        @{ Name = 'MaxTessLevel';         Value = 0; Desc = 'Maximum Tessellation Level = Off' }
        @{ Name = 'GPUScalingEnable';     Value = 0; Desc = 'GPU Scaling = Off' }
        @{ Name = 'EnableAnonymousData';  Value = 0; Desc = 'Telemetry (anonymous data) = Disabled' }
        @{ Name = 'CheckForUpdates';      Value = 0; Desc = 'Auto-update prompts = Disabled' }
    )

    foreach ($s in $settings) {
        Set-ItemProperty -Path $hivePath -Name $s.Name -Value $s.Value -Type DWord -Force -ErrorAction SilentlyContinue
        Write-OK $s.Desc
    }

    Write-OK 'Radeon Software registry settings applied.'
}

# =============================================================================
#  STEP 9: Disable residual AMD background services + scheduled tasks
#
#  AtlasOS recommends disabling:
#    AMD Crash Defender (AMDCrashDefenderService) -- increases boot time, no user value
#    AMD Log Utility   (amdlog)                  -- diagnostic logging daemon
#    AMD External Events Utility                 -- required for FreeSync; skip if -KeepVrr
#
#  FIX: service search now uses a single Where-Object covering both ServiceName
#  and DisplayName in one pass over Get-Service output, removing redundant
#  double-lookup logic.
# =============================================================================
function Disable-AmdServices {
    param([bool]$KeepVrr)
    Write-Step 'Disabling AMD residual background services'

    # Each hashtable has Short (ServiceName) and Long (DisplayName)
    $targets = [System.Collections.Generic.List[hashtable]]@(
        @{ Short = 'AMDCrashDefenderService'; Long = 'AMD Crash Defender' }
        @{ Short = 'amdlog';                  Long = 'AMD Log Utility' }
    )
    if (-not $KeepVrr) {
        $targets.Add(@{ Short = 'AMD External Events Utility'; Long = 'AMD External Events Utility' })
        $targets.Add(@{ Short = 'amdxe';                       Long = 'AMD External Events Utility' })
    } else {
        Write-Warn 'AMD External Events Utility: kept (-KeepVrr, required for FreeSync/VRR).'
    }

    # FIX: single Get-Service call; match on all four name/display combinations
    $allServices = Get-Service -ErrorAction SilentlyContinue
    $seen        = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

    foreach ($target in $targets) {
        $svc = $allServices | Where-Object {
            $_.Name        -eq $target.Short -or $_.DisplayName -eq $target.Long -or
            $_.Name        -eq $target.Long  -or $_.DisplayName -eq $target.Short
        } | Select-Object -First 1

        if ($svc -and $seen.Add($svc.Name)) {
            try {
                if ($svc.Status -eq 'Running') {
                    Stop-Service -Name $svc.Name -Force -ErrorAction SilentlyContinue
                }
                Set-Service -Name $svc.Name -StartupType Disabled -ErrorAction SilentlyContinue
                Write-OK "Disabled service: $($svc.DisplayName) [$($svc.Name)]"
            } catch {
                Write-Warn "Could not fully disable '$($svc.Name)': $_"
            }
        } elseif (-not $svc) {
            Write-Warn "Service not found (may have been stripped pre-install): $($target.Long)"
        }
    }

    # ---- Disable residual AMD scheduled tasks --------------------------------
    $amdTasks = Get-ScheduledTask -ErrorAction SilentlyContinue |
                Where-Object { $_.TaskName -match 'StartCN|StartDVR|AMD' }
    foreach ($task in $amdTasks) {
        try {
            Disable-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath `
                -ErrorAction SilentlyContinue | Out-Null
            Write-OK "Disabled scheduled task: $($task.TaskName)"
        } catch {
            Write-Warn "Could not disable task '$($task.TaskName)': $_"
        }
    }

    Write-OK 'AMD service cleanup complete.'
}

# =============================================================================
#  STEP 10: Force P-State 0 (optional, advanced)
#
#  Sets PP_PhmUseRcvActivityForPower and PP_SclkDeepSleepDisable in the AMD
#  display adapter registry keys (VEN_1002) to prevent dynamic clock scaling.
#
#  WARNING: Keeps GPU at maximum clock at all times.
#  Not recommended for laptops or poorly cooled systems.
# =============================================================================
function Set-AmdPStateForce0 {
    Write-Step 'Forcing AMD GPU P-State 0 (max performance at all times)'
    Write-Warn 'NOTE: Not recommended for laptops or poorly cooled desktops!'

    $gpuClass = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
    $applied  = 0

    Get-ChildItem -LiteralPath $gpuClass -ErrorAction SilentlyContinue |
    ForEach-Object {
        $props = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
        if (-not $props) { return }
        $isAmd = (
            ($props.PSObject.Properties['MatchingDeviceId'] -and $props.MatchingDeviceId -match 'VEN_1002') -or
            ($props.PSObject.Properties['DriverDesc']       -and $props.DriverDesc       -match 'AMD|Radeon|ATI')
        )
        if (-not $isAmd) { return }

        Set-ItemProperty -Path $_.PSPath -Name 'PP_PhmUseRcvActivityForPower' -Value 0 -Type DWord -Force -ErrorAction SilentlyContinue
        Set-ItemProperty -Path $_.PSPath -Name 'PP_SclkDeepSleepDisable'      -Value 1 -Type DWord -Force -ErrorAction SilentlyContinue
        Set-ItemProperty -Path $_.PSPath -Name 'KMD_EnableComputePreemption'  -Value 0 -Type DWord -Force -ErrorAction SilentlyContinue
        Write-OK "  P-State 0 set: $($_.PSPath)"
        $applied++
    }

    if ($applied -eq 0) {
        Write-Warn 'No AMD adapter registry keys found. Driver may not be installed yet -- re-run after rebooting.'
    } else {
        Write-OK "P-State 0 applied to $applied adapter key(s)."
    }
}

# =============================================================================
#  MAIN
# =============================================================================
function Main {
    # Create WorkDir first so Append-Log never silently drops messages
    if (-not (Test-Path $WorkDir)) {
        New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
    }

    Write-Host ''
    Write-Host 'o=========================================================o' -ForegroundColor Magenta
    Write-Host '|  AtlasOS -- AMD Driver Silent Install & Configure      |' -ForegroundColor Magenta
    Write-Host 'o=========================================================o' -ForegroundColor Magenta
    Write-Host ''
    Write-OK "Work directory : $WorkDir"
    Write-OK "Log file       : $Script:LogFile"
    if ($DryRun)        { Write-Warn 'DRY RUN mode -- nothing will be downloaded or installed.' }
    if ($IncludeAudio)  { Write-OK  'Audio packages : will be kept (-IncludeAudio)' }
    if ($KeepVrr)       { Write-OK  'VRR services   : will be kept (-KeepVrr)' }
    if ($ForcePState0)  { Write-Warn 'P-State 0 will be forced (ensure good cooling!)' }

    # -- Resolve interactive user SID (needed to write Radeon Software settings)
    $consoleUserSid = Get-ConsoleUserSid

    # -- GPU detection --------------------------------------------------------
    $gpu = Get-AmdGpu

    # -- Resolve driver URL ---------------------------------------------------
    if ([string]::IsNullOrEmpty($DriverUrl)) {
        try {
            $driverInfo = Get-LatestAmdDriverUrl -IsLaptop $gpu.IsLaptop
            $DriverUrl  = $driverInfo.Url
        } catch {
            if ($DryRun) {
                Write-Warn "Auto-detect failed (real run needs -DriverUrl): $_"
                $DriverUrl = '<auto-detect failed -- use -DriverUrl to specify>'
            } else {
                Write-Fail $_
                Write-Fail 'Specify the installer with -DriverUrl "<url or path>".'
                exit 1
            }
        }
    } else {
        Write-Step 'Using manually specified driver'
        Write-OK $DriverUrl
    }

    # -- Dry run output -------------------------------------------------------
    if ($DryRun) {
        $audioTag = if ($IncludeAudio) { ' + audio packages' } else { '' }
        $hdaTag   = if ($IncludeAudio -or $KeepHdaBus) { ' (HDA Bus kept)' } else { '' }
        $vrTag    = if ($KeepVrr) { ' (External Events kept)' } else { '' }
        $sidTag   = if ($consoleUserSid) { "HKU:\$consoleUserSid\..." } else { 'current HKCU (SID unknown)' }
        Write-Host ''
        Write-Host '  [DRY RUN] Steps that would execute:' -ForegroundColor Yellow
        Write-Host "    1. Download : $DriverUrl" -ForegroundColor Gray
        Write-Host "    2. Extract  : 7-Zip SFX" -ForegroundColor Gray
        Write-Host "    3. Strip    : keep AMD Display Driver + AMD Settings$audioTag" -ForegroundColor Gray
        Write-Host "    4. Manifest : write valid empty XML/JSON stubs for task manifests" -ForegroundColor Gray
        Write-Host "    5. Install  : Setup.exe -INSTALL -LOG ..." -ForegroundColor Gray
        Write-Host "    6. Registry : Radeon settings -> $sidTag" -ForegroundColor Gray
        Write-Host '    7. MPO      : HKLM:\...\Dwm OverlayTestMode = 5' -ForegroundColor Gray
        Write-Host "    8. Services : disable AMD Crash Defender, Log Utility$vrTag" -ForegroundColor Gray
        if ($ForcePState0) {
            Write-Host '    9. P-State  : PP_PhmUseRcvActivityForPower=0, PP_SclkDeepSleepDisable=1' -ForegroundColor Gray
        }
        Write-Host ''
        return
    }

    # -- Get 7-Zip ------------------------------------------------------------
    $sevenZip = Get-SevenZip

    # -- Download -------------------------------------------------------------
    $driverExe = Get-DriverPackage -Url $DriverUrl

    # -- Extract --------------------------------------------------------------
    $extractDir = Expand-DriverPackage -ExePath $driverExe -SevenZip $sevenZip

    # -- Strip bloat ----------------------------------------------------------
    $keepHda = $IncludeAudio.IsPresent -or $KeepHdaBus.IsPresent
    Remove-InstallerBloat -ExtractDir $extractDir -IncludeAudio $IncludeAudio.IsPresent -KeepHdaBus $keepHda

    # -- Install --------------------------------------------------------------
    Install-AmdDriver -ExtractDir $extractDir

    # -- Radeon Software registry settings ------------------------------------
    Set-RadeonSoftwareSettings -ConsoleUserSid $consoleUserSid

    # -- MPO ------------------------------------------------------------------
    Disable-MultiplaneOverlay

    # -- AMD services ---------------------------------------------------------
    Disable-AmdServices -KeepVrr $KeepVrr.IsPresent

    # -- P-State 0 (optional) -------------------------------------------------
    if ($ForcePState0) { Set-AmdPStateForce0 }

    # -- Summary --------------------------------------------------------------
    Write-Host ''
    Write-Host '==========================================================' -ForegroundColor Green
    Write-Host '  Installation complete. Please REBOOT before gaming.    ' -ForegroundColor Green
    Write-Host '                                                          ' -ForegroundColor Green
    Write-Host '  Manual steps (from Radeon Software after reboot):      ' -ForegroundColor Green
    Write-Host '    Settings > Display tab:                               ' -ForegroundColor DarkGray
    Write-Host '      - Color Depth: match your monitor specification     ' -ForegroundColor DarkGray
    Write-Host '      - AMD FreeSync: enable if your monitor supports it  ' -ForegroundColor DarkGray
    Write-Host '    Settings > Graphics tab > Advanced:                   ' -ForegroundColor DarkGray
    Write-Host '      - Verify Texture Filtering Quality = Performance    ' -ForegroundColor DarkGray
    Write-Host '    Settings > Hotkeys tab: disable all hotkeys           ' -ForegroundColor DarkGray
    Write-Host '    Settings > Preferences tab: disable all options       ' -ForegroundColor DarkGray
    Write-Host '    Win+R: rundll32 display.dll,ShowAdapterSettings 0    ' -ForegroundColor DarkGray
    Write-Host '      - Set monitor resolution and refresh rate           ' -ForegroundColor DarkGray
    Write-Host "  Log: $Script:LogFile" -ForegroundColor Green
    Write-Host '==========================================================' -ForegroundColor Green
}

# =============================================================================
#  ENTRY POINT
# =============================================================================
try {
    Main
} catch {
    Write-Host ''
    Write-Fail "FATAL: $_"
    Write-Fail "Installation aborted. Check log: $Script:LogFile"
    exit 1
}

