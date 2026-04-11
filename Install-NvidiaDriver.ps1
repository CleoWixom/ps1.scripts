#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Atlas-recommended silent NVIDIA driver installation and configuration.

.DESCRIPTION
    Automates the full NVIDIA post-install workflow described in the AtlasOS docs:
      1. Detects the installed NVIDIA GPU via WMI
      2. Queries the NVIDIA API for the latest Game Ready Driver (WHQL, DCH)
      3. Downloads the driver package
      4. Extracts with 7-Zip and strips all bloat (mirrors NVCleanstall behaviour):
           keeps only Display.Driver, NVI2, and (optionally) Optimus
      5. Patches setup.cfg to remove EULA / telemetry entries
      6. Silently installs with -clean flag
      7. Disables Multiplane Overlay (MPO)   -- Disable MPO checkbox in NVCleanstall
      8. Applies NVIDIA Control Panel 3D / display settings via registry
         (Anisotropic Off, Low Latency On, Max Performance power, VSync Off, etc.)
      9. Forces P-State 0 (optional, per Atlas "advanced" section)
     10. Downloads NVIDIA Profile Inspector and disables CUDA - Force P2 State
         (required step when P-State 0 is forced)

.NOTES
    What this script CANNOT automate:
      - Monitor resolution and refresh rate (hardware-specific)
      - Digital vibrance (personal preference)
      - DDU clean uninstall in Safe Mode (requires a reboot cycle; run DDU manually
        before this script for the cleanest result)

    References:
      https://docs.atlasos.net/post-install/drivers/nvidia/
      https://github.com/ZenitH-AT/nvidia-update (GPU -> pfid mapping approach)
      https://github.com/Orbmu2k/nvidiaProfileInspector

.PARAMETER IsLaptop
    Add the Optimus component to the install (required for laptops with hybrid graphics).

.PARAMETER SkipNvcp
    Skip applying NVIDIA Control Panel settings via registry.

.PARAMETER ForcePState0
    Force GPU P-State 0 at all times (not recommended for laptops or poorly cooled systems).

.PARAMETER DryRun
    Show what would happen without downloading or installing anything.

.PARAMETER DriverUrl
    Manually specify a full URL to a driver .exe package (skip auto-detection).
    Useful if NVIDIA changes their download URL format.

.PARAMETER WorkDir
    Directory used for downloads and extraction. Default: C:\NvidiaInstall

.EXAMPLE
    # Standard desktop install:
    PowerShell.exe -ExecutionPolicy Bypass -File "Install-NvidiaDriver.ps1"

.EXAMPLE
    # Laptop with Optimus:
    PowerShell.exe -ExecutionPolicy Bypass -File "Install-NvidiaDriver.ps1" -IsLaptop

.EXAMPLE
    # Dry run -- preview only, nothing downloaded or installed:
    PowerShell.exe -ExecutionPolicy Bypass -File "Install-NvidiaDriver.ps1" -DryRun

.EXAMPLE
    # Force P-State 0 (desktop only, good cooling required):
    PowerShell.exe -ExecutionPolicy Bypass -File "Install-NvidiaDriver.ps1" -ForcePState0

.EXAMPLE
    # Manually specify a driver (e.g. downloaded via NVIDIA advanced search):
    PowerShell.exe -ExecutionPolicy Bypass -File "Install-NvidiaDriver.ps1" `
        -DriverUrl "https://international.download.nvidia.com/Windows/572.60/572.60-desktop-win10-win11-64bit-international-dch-whql.exe"
#>

[CmdletBinding()]
param(
    [switch]$IsLaptop,
    [switch]$SkipNvcp,
    [switch]$ForcePState0,
    [switch]$DryRun,
    [string]$DriverUrl = '',
    [string]$WorkDir   = 'C:\NvidiaInstall'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# =============================================================================
#  LOGGING
# =============================================================================
$Script:LogFile = Join-Path $WorkDir 'nvidia-install.log'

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
    try {
        Add-Content -Path $Script:LogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch { }
}

# =============================================================================
#  HELPER: File download with retry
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
            $wc.Headers.Add('User-Agent', 'NvidiaInstaller/1.0')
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
#  HELPER: Find or download 7-Zip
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

    # Download 7za.exe standalone (no install required)
    Write-Warn '7-Zip not found -- downloading 7za.exe standalone...'
    $dir = Join-Path $WorkDir '7zip'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null

    $7zaExe = Join-Path $dir '7za.exe'
    if (-not (Test-Path $7zaExe)) {
        $7zrExe   = Join-Path $dir '7zr.exe'
        $7zExtra  = Join-Path $dir '7z-extra.7z'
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
#  STEP 1: Detect installed NVIDIA GPU
# =============================================================================
function Get-NvidiaGpu {
    Write-Step 'Detecting NVIDIA GPU'

    $gpus = Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop |
            Where-Object { $_.Name -match 'NVIDIA' -or $_.AdapterCompatibility -match 'NVIDIA' }

    if (-not $gpus) {
        throw 'No NVIDIA GPU detected. Verify the GPU is installed and drivers are visible in Device Manager.'
    }

    # FIX: AdapterRAM can be $null (Hyper-V, some drivers) -- coalesce to 0 before sorting
    $gpu = $gpus |
           Sort-Object -Property { if ($null -ne $_.AdapterRAM) { $_.AdapterRAM } else { 0L } } -Descending |
           Select-Object -First 1

    Write-OK "GPU name      : $($gpu.Name)"

    $ramDisplay = if ($null -ne $gpu.AdapterRAM -and $gpu.AdapterRAM -gt 0) {
        "$([math]::Round($gpu.AdapterRAM / 1GB, 1)) GB"
    } else {
        'unknown'
    }
    Write-OK "Video memory  : $ramDisplay"

    # Extract PCI Device ID (hex) from PNPDeviceID -- needed for pfid lookup
    # PNPDeviceID format: PCI\VEN_10DE&DEV_2684&...
    $devId = ''
    if ($gpu.PNPDeviceID -match 'DEV_([0-9A-Fa-f]{4})') {
        $devId = $Matches[1].ToLower()
        Write-OK "PCI Device ID : 0x$devId"
    }

    return [PSCustomObject]@{
        Name     = $gpu.Name
        DevId    = $devId
        IsLaptop = ($gpu.Name -match 'Laptop|Mobile|Max-Q' -or $IsLaptop.IsPresent)
    }
}

# =============================================================================
#  STEP 2: Resolve GPU product family ID (pfid) via NVIDIA data
#
#  Uses the maintained mapping from ZenitH-AT/nvidia-data:
#    https://raw.githubusercontent.com/ZenitH-AT/nvidia-data/main/gpu-data.json
#  JSON format: { "devices": { "<hex_dev_id>": { "pfid": <int>, ... } } }
# =============================================================================
function Get-GpuPfid {
    param([string]$DevId)

    Write-Step 'Resolving GPU product family ID (pfid)'

    $dataUrl   = 'https://raw.githubusercontent.com/ZenitH-AT/nvidia-data/main/gpu-data.json'
    $cacheFile = Join-Path $WorkDir 'gpu-data.json'

    try {
        $wc = New-Object System.Net.WebClient
        $wc.Headers.Add('User-Agent', 'NvidiaInstaller/1.0')
        $wc.DownloadFile($dataUrl, $cacheFile)
    } catch {
        throw "Could not download GPU data: $_"
    }

    $data = Get-Content $cacheFile -Raw | ConvertFrom-Json

    if (-not $data.devices.PSObject.Properties[$DevId]) {
        # FIX: string concatenation with + in throw only captures first operand in PS.
        #      Use a single string or subexpression instead.
        throw "Device ID '0x$DevId' not found in GPU data. Use -DriverUrl to specify the driver manually."
    }

    $pfid = $data.devices.PSObject.Properties[$DevId].Value.pfid
    Write-OK "pfid: $pfid"
    return [int]$pfid
}

# =============================================================================
#  STEP 3: Query NVIDIA AjaxDriverService for the latest GRD (WHQL, DCH)
# =============================================================================
function Get-LatestDriverInfo {
    param(
        [int] $Pfid,
        [bool]$Notebook
    )

    Write-Step 'Querying NVIDIA API for latest driver'

    # osID 57 = Windows 10/11 64-bit; dch=1 = DCH driver (modern standard)
    $apiUrl = 'https://gfwsl.geforce.com/services_toolkit/services/com/nvidia/services/AjaxDriverService.php' +
              "?func=DriverManualLookup&pfid=$Pfid&osID=57&dch=1&isWHQL=1&sort1=0&numberOfResults=1"

    try {
        $resp    = Invoke-RestMethod -Uri $apiUrl -TimeoutSec 30 `
                       -Headers @{ 'User-Agent' = 'NvidiaInstaller/1.0' }
        $info    = $resp.IDS[0].downloadInfo
        $version = $info.Version
        $dlUrl   = $info.DownloadURL
    } catch {
        throw "NVIDIA API query failed: $_"
    }

    if ([string]::IsNullOrEmpty($version) -or [string]::IsNullOrEmpty($dlUrl)) {
        throw 'NVIDIA API returned an empty response. Try -DriverUrl to specify the URL manually.'
    }

    Write-OK "Latest driver version : $version"
    Write-OK "Download URL          : $dlUrl"

    return [PSCustomObject]@{ Version = $version; Url = $dlUrl }
}

# =============================================================================
#  STEP 4: Report installed driver version (informational)
# =============================================================================
function Get-InstalledDriverVersion {
    $ver = (Get-CimInstance -ClassName Win32_VideoController -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match 'NVIDIA' } |
            Select-Object -First 1).DriverVersion

    if (-not $ver) { return '0.0.0.0' }

    # Windows driver version format (e.g. 31.0.15.7260) -- last segment encodes NVIDIA version.
    # Returned as-is; used only for informational display.
    return $ver
}

# =============================================================================
#  STEP 5: Download driver package
# =============================================================================
function Get-DriverPackage {
    param([string]$Url)

    $fileName = Split-Path $Url -Leaf
    $destPath = Join-Path $WorkDir $fileName

    if (Test-Path $destPath) {
        # FIX: use explicit cast to [long] for reliable comparison under StrictMode
        $existing = (Get-Item $destPath).Length
        if ($existing -gt ([long]100 * 1MB)) {
            Write-OK "Driver package already downloaded: $fileName ($([math]::Round($existing / 1MB, 0)) MB)"
            return $destPath
        }
        Write-Warn "Existing file too small ($existing bytes), re-downloading..."
        Remove-Item $destPath -Force
    }

    Save-File -Url $Url -Destination $destPath -Retries 3
    return $destPath
}

# =============================================================================
#  STEP 6: Extract package and strip bloat
#
#  Folders kept (Desktop):     Display.Driver  NVI2
#  Folders added for Laptops:  Optimus
#  Everything else is deleted  (GFExperience, HDAudio, 3DVision, NvCamera,
#                                NvTelemetry, ShadowPlay, NVDWU, PhysX, ...)
# =============================================================================
function Expand-DriverPackage {
    param(
        [string]$ExePath,
        [string]$SevenZip,
        [bool]  $IsLaptop
    )

    Write-Step 'Extracting and stripping driver package'

    $extractDir = Join-Path $WorkDir 'DriverExtracted'

    if (Test-Path $extractDir) {
        Write-Warn "Removing previous extraction: $extractDir"
        Remove-Item $extractDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    Write-Warn 'Extracting driver package (this may take a minute)...'
    $exitCode = (Start-Process -FilePath $SevenZip `
        -ArgumentList "x `"$ExePath`" -o`"$extractDir`" -y" `
        -NoNewWindow -PassThru -Wait).ExitCode

    if ($exitCode -ne 0) {
        throw "7-Zip extraction failed with exit code $exitCode."
    }

    Write-OK "Extracted to: $extractDir"

    # Define which component folders to KEEP
    $keepFolders = [System.Collections.Generic.HashSet[string]]::new(
        [StringComparer]::OrdinalIgnoreCase)
    @('Display.Driver', 'NVI2') | ForEach-Object { [void]$keepFolders.Add($_) }
    if ($IsLaptop) {
        [void]$keepFolders.Add('Optimus')
        Write-Warn 'Laptop mode: keeping Optimus component.'
    }

    # Remove all subdirectories not in the keep list
    $removed = 0
    Get-ChildItem -LiteralPath $extractDir -Directory -ErrorAction SilentlyContinue |
    ForEach-Object {
        if (-not $keepFolders.Contains($_.Name)) {
            Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
            Write-Warn "  Removed component folder: $($_.Name)"
            $removed++
        } else {
            Write-OK "  Kept component folder   : $($_.Name)"
        }
    }
    Write-OK "Stripped $removed component folder(s)."

    # Patch setup.cfg: remove EULA / telemetry / privacy file entries
    # These lines cause the installer to look for files that no longer exist after stripping
    $cfgPath = Join-Path $extractDir 'setup.cfg'
    if (Test-Path $cfgPath) {
        Write-Warn 'Patching setup.cfg (removing EULA / telemetry entries)...'
        $original = Get-Content $cfgPath -ErrorAction Stop
        $patched  = $original | Where-Object {
            # FIX: original regex was missing the closing quote -- corrected pattern
            $_ -notmatch 'name="\$\{\{(EulaHtmlFile|FunctionalConsentFile|PrivacyPolicyFile)\}\}"'
        }
        $patched | Set-Content $cfgPath -Encoding UTF8
        Write-OK "setup.cfg patched ($($original.Count - $patched.Count) line(s) removed)."
    } else {
        Write-Warn "setup.cfg not found at $cfgPath -- skipping patch."
    }

    return $extractDir
}

# =============================================================================
#  STEP 7: Silent driver install
# =============================================================================
function Install-Driver {
    param([string]$ExtractDir)

    Write-Step 'Installing driver silently'

    $setupExe = Join-Path $ExtractDir 'setup.exe'
    if (-not (Test-Path $setupExe)) {
        throw "setup.exe not found in extracted directory: $ExtractDir"
    }

    Write-Warn 'Running: setup.exe -s -noreboot -noeula -clean'
    Write-Warn 'This may take several minutes...'

    $proc = Start-Process -FilePath $setupExe `
        -ArgumentList '-s -noreboot -noeula -clean' `
        -PassThru -Wait

    # FIX: was using string concatenation with + across two Write-Warn calls,
    #      which silently drops the second string. Use a single string.
    if ($proc.ExitCode -notin @(0, 1)) {
        Write-Warn "setup.exe exited with code $($proc.ExitCode). Verify the driver was installed correctly in Device Manager."
    } else {
        Write-OK "Driver installed (exit code: $($proc.ExitCode))."
    }
}

# =============================================================================
#  STEP 8: Disable Multiplane Overlay (MPO)
#
#  Corresponds to "Disable Multiplane Overlay (MPO)" in NVCleanstall.
#  MPO can cause stutter and black screen issues on some configurations.
#  Registry key: HKLM:\SOFTWARE\Microsoft\Windows\Dwm  OverlayTestMode = 5
# =============================================================================
function Disable-MultiplaneOverlay {
    Write-Step 'Disabling Multiplane Overlay (MPO)'

    $regPath = 'HKLM:\SOFTWARE\Microsoft\Windows\Dwm'
    Set-ItemProperty -Path $regPath -Name 'OverlayTestMode' -Value 5 -Type DWord -Force
    Write-OK 'MPO disabled (OverlayTestMode = 5).'
}

# =============================================================================
#  STEP 9: Apply NVIDIA Control Panel settings via registry
#
#  Some settings live in the NVAPI DRS binary database (nvdrsdb.bin) and must be
#  applied via NVIDIA Profile Inspector (handled in Step 11).
#
#  Settings applied here via registry:
#    - Output dynamic range: Full
#    - PowerMizer (power management mode): Prefer Maximum Performance
#
#  Settings applied via NvidiaProfileInspector (Step 11):
#    - Anisotropic Filtering: Off
#    - Antialiasing Gamma Correction: Off
#    - Low Latency Mode: On
#    - Shader Cache Size: Unlimited
#    - Texture Filtering Quality: High Performance
#    - Threaded Optimization: Off
#    - Vertical Sync: Off
# =============================================================================
function Set-NvControlPanelSettings {
    Write-Step 'Applying NVIDIA Control Panel settings (registry)'

    # -- PowerMizer: Prefer Maximum Performance -----------------------------------
    # HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-...}\000x
    # PerfLevelSrc: 0x3322 = Prefer Maximum Performance on AC and DC
    $gpuClass = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
    $powerMizerSet = $false
    Get-ChildItem -LiteralPath $gpuClass -ErrorAction SilentlyContinue |
    ForEach-Object {
        $props = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
        if ($props -and ($props.PSObject.Properties['MatchingDeviceId']) -and
            $props.MatchingDeviceId -match 'VEN_10DE') {
            Set-ItemProperty -Path $_.PSPath -Name 'PerfLevelSrc'     -Value 0x3322 -Type DWord -Force
            Set-ItemProperty -Path $_.PSPath -Name 'PowerMizerEnable' -Value 1      -Type DWord -Force
            Set-ItemProperty -Path $_.PSPath -Name 'PowerMizerLevel'  -Value 1      -Type DWord -Force
            Write-OK "PowerMizer set to Prefer Maximum Performance: $($_.PSPath)"
            $powerMizerSet = $true
        }
    }
    if (-not $powerMizerSet) {
        Write-Warn 'No NVIDIA adapter keys matched for PowerMizer. The driver may not be installed yet.'
    }

    Write-Warn 'Threaded Optimization / VSync / Anisotropic will be set via Profile Inspector (Step 11).'

    # -- Output Dynamic Range: Full -----------------------------------------------
    # Per-display setting stored in the video adapter registry branch.
    $videoBase = 'HKLM:\SYSTEM\CurrentControlSet\Control\Video'
    Get-ChildItem -LiteralPath $videoBase -ErrorAction SilentlyContinue |
    ForEach-Object {
        Get-ChildItem -LiteralPath $_.PSPath -ErrorAction SilentlyContinue |
        ForEach-Object {
            $props = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
            if ($props -and (
                ($props.PSObject.Properties['Device_Description'] -and $props.Device_Description -match 'NVIDIA') -or
                ($props.PSObject.Properties['ProviderName']       -and $props.ProviderName       -match 'NVIDIA')
            )) {
                Set-ItemProperty -Path $_.PSPath -Name 'NV_PrimaryOutput_DynamicRange' `
                    -Value 1 -Type DWord -Force -ErrorAction SilentlyContinue
                Write-OK "Dynamic range = Full set for: $($_.PSPath)"
            }
        }
    }

    Write-OK 'Registry-based NVCP settings applied.'
}

# =============================================================================
#  STEP 10: Force P-State 0 (optional, advanced)
#
#  Directly from Atlas docs:
#    Iterates all NVIDIA display adapter registry keys and sets
#    DisableDynamicPstate = 1 on each.
# =============================================================================
function Set-PStateForce0 {
    Write-Step 'Forcing P-State 0 (max GPU performance at all times)'
    Write-Warn 'NOTE: Not recommended for laptops or systems with poor cooling!'

    $query = 'HKLM\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'

    # FIX: redirect stderr to stdout (2>&1) and filter, instead of 2>$null which
    #      does not work reliably for external commands piped in PowerShell.
    $regOutput = & reg query $query /t REG_SZ /s /e /f 'NVIDIA' 2>&1
    $regKeys   = $regOutput | Where-Object { $_ -is [string] -and $_ -match '^HK' }

    if (-not $regKeys) {
        Write-Warn 'No NVIDIA adapter registry keys found for P-State. Skipping.'
        return
    }

    foreach ($key in $regKeys) {
        & reg add $key /v 'DisableDynamicPstate' /t REG_DWORD /d '1' /f 2>&1 | Out-Null
        Write-OK "  DisableDynamicPstate = 1 -> $key"
    }

    Write-OK 'P-State 0 forced. Remember to also set CUDA - Force P2 State = Off in Step 11.'
}

# =============================================================================
#  STEP 11: NVIDIA Profile Inspector -- apply 3D profile settings
#
#  NvidiaProfileInspector.exe can import a .nip (XML) profile file directly.
#  This handles settings that LIVE in the NVAPI DRS binary (nvdrsdb.bin)
#  and cannot be set via simple registry writes:
#    - Anisotropic Filtering: Off
#    - Antialiasing Gamma Correction: Off
#    - Low Latency Mode: On (1 pre-rendered frame)
#    - Shader Cache Size: Unlimited
#    - Texture Filtering Quality: High Performance
#    - Vertical Sync: Off
#    - Threaded Optimization: Off
#    - CUDA - Force P2 State: Off (critical when P-State 0 is forced)
# =============================================================================
function Invoke-NvidiaProfileInspector {
    param([bool]$IncludeCudaP2)

    Write-Step 'Applying 3D profile settings via NVIDIA Profile Inspector'

    # Download NVIDIA Profile Inspector (portable, no install)
    $npiDir = Join-Path $WorkDir 'NvidiaProfileInspector'
    $npiExe = Join-Path $npiDir  'nvidiaProfileInspector.exe'
    $npiZip = Join-Path $WorkDir 'nvidiaProfileInspector.zip'

    if (-not (Test-Path $npiExe)) {
        Write-Warn 'Downloading NVIDIA Profile Inspector...'
        try {
            $release = Invoke-RestMethod `
                -Uri 'https://api.github.com/repos/Orbmu2k/nvidiaProfileInspector/releases/latest' `
                -Headers @{ 'User-Agent' = 'NvidiaInstaller/1.0' } `
                -TimeoutSec 30
            $asset = $release.assets | Where-Object { $_.name -like '*.zip' } | Select-Object -First 1
            if (-not $asset) { throw 'No ZIP asset found in NvidiaProfileInspector release.' }
            Save-File -Url $asset.browser_download_url -Destination $npiZip
        } catch {
            Write-Warn "Could not download NvidiaProfileInspector: $_"
            Write-Warn 'Skipping 3D profile settings. Apply them manually from NVIDIA Control Panel.'
            return
        }

        New-Item -ItemType Directory -Path $npiDir -Force | Out-Null
        Expand-Archive -Path $npiZip -DestinationPath $npiDir -Force
        Remove-Item $npiZip -Force -ErrorAction SilentlyContinue

        $found = Get-ChildItem -Path $npiDir -Filter 'nvidiaProfileInspector.exe' -Recurse |
                 Select-Object -First 1
        if (-not $found) { throw 'nvidiaProfileInspector.exe not found after extraction.' }
        if ($found.FullName -ne $npiExe) { Copy-Item $found.FullName $npiExe -Force }
    }

    Write-OK "Profile Inspector: $npiExe"

    # -- Build the .nip profile XML -----------------------------------------------
    # Setting IDs come from the NVAPI profile system (well-known constants).
    # Profile: "Base Profile" applies to all applications.
    #
    # Key setting IDs used:
    #   ANISO_FILTER_MODE         0x101E61A9  (0x00000001 = Off)
    #   ANTIALIASING_GAMMA_CLAMP  0x10D1CB25  (0x00000000 = Off)
    #   PRERENDERLIMIT            0x007BA09E  (0x00000001 = On / 1 frame)
    #   PREFERRED_PSTATE          0x1057EB71  (0x00000008 = Prefer Max Performance)
    #   SHADER_CACHE_SIZE         0x00ACF4D8  (0xFFFFFFFF = Unlimited)
    #   TEXTURE_ANISO_FILTER_OPT  0x084CD79F  (0x00000001 = High Performance)
    #   THREAD_OPTIMIZATION       0x00A0F834  (0x00000000 = Off)
    #   VSYNCMODE                 0x10ECDB82  (0x00000008 = Force Off)
    #   CUDA_FORCE_P2_STATE       0x54E59F85  (0x00000000 = Off)

    # FIX: build cudaP2 XML fragment separately so the heredoc stays clean
    #      (empty line in XML when IncludeCudaP2 is false was harmless but messy)
    $cudaP2Xml = ''
    if ($IncludeCudaP2) {
        $cudaP2Xml = "`n    <Property name=`"CUDA - Force P2 State`" id=`"0x54E59F85`" values=`"0x00000000`" valueraw=`"0x00000000`"/>"
    }

    $nipContent = @"
<?xml version="1.0" encoding="utf-16"?>
<ProfileSettings>
  <Profile name="Base Profile" showon="All" settings="user">
    <Property name="Anisotropic filtering setting"
              id="0x101E61A9" values="0x00000001" valueraw="0x00000001"/>
    <Property name="Antialiasing - Gamma correction"
              id="0x10D1CB25" values="0x00000000" valueraw="0x00000000"/>
    <Property name="Maximum pre-rendered frames"
              id="0x007BA09E" values="0x00000001" valueraw="0x00000001"/>
    <Property name="Power management mode"
              id="0x1057EB71" values="0x00000008" valueraw="0x00000008"/>
    <Property name="Shader Cache Size"
              id="0x00ACF4D8" values="0xFFFFFFFF" valueraw="0xFFFFFFFF"/>
    <Property name="Texture filtering - Quality"
              id="0x084CD79F" values="0x00000001" valueraw="0x00000001"/>
    <Property name="Threaded optimization"
              id="0x00A0F834" values="0x00000000" valueraw="0x00000000"/>
    <Property name="Vertical Sync"
              id="0x10ECDB82" values="0x00000008" valueraw="0x00000008"/>$cudaP2Xml
  </Profile>
</ProfileSettings>
"@

    $nipFile = Join-Path $WorkDir 'atlas-nvidia-profile.nip'
    [System.IO.File]::WriteAllText($nipFile, $nipContent, [System.Text.Encoding]::Unicode)
    Write-OK "Profile file written: $nipFile"

    # Apply via CLI
    Write-Warn 'Importing profile into NVIDIA driver...'
    $proc = Start-Process -FilePath $npiExe -ArgumentList "`"$nipFile`"" `
                -PassThru -Wait -NoNewWindow
    # FIX: string concatenation with + in Write-Warn silently drops the second string.
    #      Merged into a single string.
    if ($proc.ExitCode -ne 0) {
        Write-Warn "NvidiaProfileInspector exited with code $($proc.ExitCode). Verify settings manually in Profile Inspector."
    } else {
        Write-OK '3D profile settings applied successfully.'
    }

    if ($IncludeCudaP2) {
        Write-OK 'CUDA - Force P2 State = OFF applied (required for P-State 0).'
    }
}

# =============================================================================
#  MAIN
# =============================================================================
function Main {
    # FIX: create WorkDir (and therefore initialise the log path) before any
    #      logging calls, so Append-Log does not silently fail on first use.
    if (-not (Test-Path $WorkDir)) {
        New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
    }

    Write-Host ''
    Write-Host 'o=========================================================o' -ForegroundColor Magenta
    Write-Host '|  AtlasOS -- NVIDIA Driver Silent Install & Configure   |' -ForegroundColor Magenta
    Write-Host 'o=========================================================o' -ForegroundColor Magenta
    Write-Host ''
    Write-OK "Work directory : $WorkDir"
    Write-OK "Log file       : $Script:LogFile"
    if ($DryRun)       { Write-Warn 'DRY RUN mode -- nothing will be downloaded or installed.' }
    if ($IsLaptop)     { Write-OK  'Mode           : Laptop (Optimus included)' }
    if ($ForcePState0) { Write-Warn 'P-State 0 will be forced (ensure good cooling!)' }

    # -- Show currently installed driver version (informational) ------------------
    $installedVer = Get-InstalledDriverVersion
    if ($installedVer -ne '0.0.0.0') {
        Write-OK "Installed driver   : $installedVer"
    } else {
        Write-Warn 'No NVIDIA driver currently installed (or not detectable before reboot).'
    }

    # -- GPU detection ------------------------------------------------------------
    $gpu = Get-NvidiaGpu

    # -- Resolve driver download URL ----------------------------------------------
    if ([string]::IsNullOrEmpty($DriverUrl)) {
        # Auto-detect: pfid lookup -> NVIDIA API
        if ([string]::IsNullOrEmpty($gpu.DevId)) {
            # FIX: string concatenation with + in throw silently drops second operand.
            #      Use a single string.
            throw 'Could not determine PCI Device ID from WMI. Use -DriverUrl to specify the driver URL manually.'
        }
        $pfid       = Get-GpuPfid -DevId $gpu.DevId
        $driverInfo = Get-LatestDriverInfo -Pfid $pfid -Notebook $gpu.IsLaptop
        $DriverUrl  = $driverInfo.Url
    } else {
        Write-Step 'Using manually specified driver URL'
        Write-OK $DriverUrl
    }

    if ($DryRun) {
        Write-Host ''
        Write-Host '  [DRY RUN] The following steps would execute:' -ForegroundColor Yellow
        Write-Host "    1. Download driver from: $DriverUrl" -ForegroundColor Gray
        Write-Host "    2. Extract + strip bloat (keep: Display.Driver, NVI2$(if ($gpu.IsLaptop){', Optimus'}))" -ForegroundColor Gray
        Write-Host '    3. Silent install: setup.exe -s -noreboot -noeula -clean' -ForegroundColor Gray
        Write-Host '    4. Disable MPO (OverlayTestMode = 5)' -ForegroundColor Gray
        if (-not $SkipNvcp) {
            Write-Host '    5. Apply NVCP settings (PowerMizer, dynamic range, 3D profile)' -ForegroundColor Gray
        }
        if ($ForcePState0) {
            Write-Host '    6. Force P-State 0 (DisableDynamicPstate = 1)' -ForegroundColor Gray
        }
        Write-Host '    7. Apply NVIDIA Profile Inspector 3D profile' -ForegroundColor Gray
        Write-Host ''
        return
    }

    # -- Get 7-Zip ----------------------------------------------------------------
    $sevenZip = Get-SevenZip

    # -- Download -----------------------------------------------------------------
    # FIX: removed dead -Version parameter (was never used inside Get-DriverPackage)
    $driverExe = Get-DriverPackage -Url $DriverUrl

    # -- Extract + strip ----------------------------------------------------------
    $extractDir = Expand-DriverPackage -ExePath $driverExe -SevenZip $sevenZip `
                      -IsLaptop $gpu.IsLaptop

    # -- Install ------------------------------------------------------------------
    Install-Driver -ExtractDir $extractDir

    # -- MPO disable --------------------------------------------------------------
    Disable-MultiplaneOverlay

    # -- NVCP registry settings ---------------------------------------------------
    if (-not $SkipNvcp) {
        Set-NvControlPanelSettings
    }

    # -- P-State 0 (optional) -----------------------------------------------------
    if ($ForcePState0) {
        Set-PStateForce0
    }

    # -- Profile Inspector -- 3D settings + CUDA P2 -------------------------------
    Invoke-NvidiaProfileInspector -IncludeCudaP2 $ForcePState0.IsPresent

    # -- Summary ------------------------------------------------------------------
    Write-Host ''
    Write-Host '==========================================================' -ForegroundColor Green
    Write-Host '  Installation complete. Please reboot before gaming.    ' -ForegroundColor Green
    Write-Host '                                                          ' -ForegroundColor Green
    Write-Host '  Manual steps remaining (from NVIDIA Control Panel):    ' -ForegroundColor Green
    Write-Host '    - Display > Change resolution:                        ' -ForegroundColor DarkGray
    Write-Host '        Set your monitor resolution + refresh rate        ' -ForegroundColor DarkGray
    Write-Host '        Output color depth (match your monitor spec)      ' -ForegroundColor DarkGray
    Write-Host '    - Display > Adjust desktop color settings:            ' -ForegroundColor DarkGray
    Write-Host '        Digital vibrance (personal preference)            ' -ForegroundColor DarkGray
    Write-Host '    - Display > Adjust desktop size and position:         ' -ForegroundColor DarkGray
    Write-Host '        Scaling mode (No scaling / Fullscreen)            ' -ForegroundColor DarkGray
    Write-Host "  Log saved to: $Script:LogFile                          " -ForegroundColor Green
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
