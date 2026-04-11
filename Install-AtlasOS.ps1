#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Fully autonomous AtlasOS v0.5.x silent installation via trusted-uninstaller-cli.
    No manual steps required.

.DESCRIPTION
    Automatically satisfies all 6 playbook <Requirements> including Tamper Protection
    via UI Automation (WinDefCtl), then downloads and runs the silent installation.

    Execution order:
      0.  Windows build check          (26100 = 24H2 / 26200 = 25H2)
      1.  [Internet]                   - connectivity check
      2.  [PluggedIn]                  - AC power check
      3.  Download all components      - WinDefCtl, CLI, playbook.apbx, 7-Zip
      4.  [DefenderToggled] Step A     - Tamper Protection OFF via UIA (WinDefCtl)
      5.  [DefenderToggled] Step B     - Real-Time Protection OFF
      6.  [NoAntivirus]                - no third-party AV present
      7.  [NoPendingUpdates]           - install pending Windows Updates
      8.  [UCPDDisabled]               - disable UCPD service
      9.  Extract playbook.apbx        - password: malte
      10. Run TrustedUninstaller.CLI.exe

.NOTES
    Requirements:
      - Windows 11 Build 26100 (24H2) or 26200 (25H2)
      - Run as Administrator
      - Internet connection (for component downloads)
      - An active interactive user session (required for UI Automation)
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# =============================================================================
# CONFIGURATION
# =============================================================================
$Script:Config = @{
    WorkDir          = "$env:SystemDrive\AtlasInstall"
    AtlasOwner       = 'Atlas-OS'
    AtlasRepo        = 'Atlas'
    CLIOwner         = 'Ameliorated-LLC'
    CLIRepo          = 'trusted-uninstaller-cli'
    CLIExeName       = 'TrustedUninstaller.CLI.exe'
    WinDefCtlOwner   = 'wesmar'
    WinDefCtlRepo    = 'WinDefCtl'
    PlaybookPassword = 'malte'
    SupportedBuilds  = @(26100, 26200)
    TaskWaitSec      = 45
    DownloadRetrySec = 3
    DownloadRetries  = 3
}

# =============================================================================
# LOGGING
# =============================================================================
$Script:LogFile = Join-Path $Script:Config.WorkDir 'atlas-install.log'

function Write-Step([string]$Text) {
    Write-Host "`n[*] $Text" -ForegroundColor Cyan
    Add-Content -Path $Script:LogFile -Value "[STEP] $(Get-Date -f 'HH:mm:ss') $Text" -ErrorAction SilentlyContinue
}
function Write-OK([string]$Text) {
    Write-Host "    [OK]   $Text" -ForegroundColor Green
    Add-Content -Path $Script:LogFile -Value "[OK]   $(Get-Date -f 'HH:mm:ss') $Text" -ErrorAction SilentlyContinue
}
function Write-Warn([string]$Text) {
    Write-Host "    [...] $Text" -ForegroundColor Yellow
    Add-Content -Path $Script:LogFile -Value "[WARN] $(Get-Date -f 'HH:mm:ss') $Text" -ErrorAction SilentlyContinue
}
function Write-Fail([string]$Text) {
    Write-Host "    [FAIL] $Text" -ForegroundColor Red
    Add-Content -Path $Script:LogFile -Value "[FAIL] $(Get-Date -f 'HH:mm:ss') $Text" -ErrorAction SilentlyContinue
}

function Assert-Condition([bool]$Condition, [string]$Message) {
    if (-not $Condition) {
        Write-Fail $Message
        throw $Message
    }
}

# =============================================================================
# GITHUB API
# =============================================================================
function Get-LatestGitHubRelease([string]$Owner, [string]$Repo) {
    $uri = "https://api.github.com/repos/$Owner/$Repo/releases/latest"
    try {
        return Invoke-RestMethod -Uri $uri `
                                 -Headers @{ 'User-Agent' = 'AtlasInstaller/3.0' } `
                                 -TimeoutSec 30
    } catch {
        throw "GitHub API error for $Owner/$Repo : $_"
    }
}

# =============================================================================
# FILE DOWNLOAD (with retry + size validation)
# =============================================================================
function Save-File([string]$Url, [string]$Destination) {
    $fileName = Split-Path $Url -Leaf
    Write-Warn "Downloading: $fileName"

    $retries = $Script:Config.DownloadRetries
    for ($attempt = 1; $attempt -le $retries; $attempt++) {
        try {
            $wc = New-Object System.Net.WebClient
            $wc.Headers.Add('User-Agent', 'AtlasInstaller/3.0')
            $wc.DownloadFile($Url, $Destination)

            $size = (Get-Item $Destination).Length
            Assert-Condition ($size -gt 0) "Downloaded file is empty: $Destination"

            Write-OK "Saved ($([math]::Round($size/1KB, 1)) KB): $fileName"
            return
        } catch {
            Write-Warn "Attempt $attempt/$retries failed: $_"
            if (Test-Path $Destination) { Remove-Item $Destination -Force -ErrorAction SilentlyContinue }
            if ($attempt -lt $retries) { Start-Sleep -Seconds $Script:Config.DownloadRetrySec }
        }
    }
    throw "Failed to download after $retries attempts: $Url"
}

# =============================================================================
# 7-ZIP (find existing or download 7za.exe standalone)
# NOTE: 7zr.exe does NOT support encrypted archives -- must use 7za.exe
# =============================================================================
function Find-Or-Get7Zip([string]$DestDir) {
    foreach ($c in @(
        "$env:ProgramFiles\7-Zip\7z.exe",
        "${env:ProgramFiles(x86)}\7-Zip\7z.exe"
    )) {
        if (Test-Path $c) { Write-OK "7-Zip found: $c"; return $c }
    }

    $inPath = Get-Command '7z' -ErrorAction SilentlyContinue
    if ($inPath) { Write-OK "7-Zip found in PATH: $($inPath.Source)"; return $inPath.Source }

    Write-Warn '7-Zip not found -- downloading 7za.exe standalone...'
    $dir = Join-Path $DestDir '7zip'
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    $7zaExe = Join-Path $dir '7za.exe'
    if (-not (Test-Path $7zaExe)) {
        $7zrExe  = Join-Path $dir '7zr.exe'
        $tmpFile = Join-Path $dir '7z-extra.7z'

        if (-not (Test-Path $7zrExe)) {
            Save-File -Url 'https://www.7-zip.org/a/7zr.exe' -Destination $7zrExe
        }
        Save-File -Url 'https://www.7-zip.org/a/7z2409-extra.7z' -Destination $tmpFile

        & $7zrExe x $tmpFile "-o$dir" -y | Out-Null
        Remove-Item $tmpFile -Force -ErrorAction SilentlyContinue

        $found = Get-ChildItem -Path $dir -Filter '7za.exe' -Recurse -ErrorAction SilentlyContinue |
                 Select-Object -First 1
        if (-not $found) { throw '7za.exe not found after extraction of 7z-extra package.' }
        if ($found.FullName -ne $7zaExe) { Copy-Item $found.FullName $7zaExe -Force }
    }

    Write-OK "7za.exe ready: $7zaExe"
    return $7zaExe
}

# =============================================================================
# STEP 0: Windows build check
# =============================================================================
function Assert-SupportedWindowsBuild {
    Write-Step 'Checking Windows build'
    $build = [int](Get-ItemPropertyValue `
        'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name 'CurrentBuildNumber')
    $supported = $Script:Config.SupportedBuilds -join ' or '
    Assert-Condition ($build -in $Script:Config.SupportedBuilds) `
        "Unsupported Windows build: $build. Required: $supported."
    Write-OK "Windows build $build is supported."
}

# =============================================================================
# REQUIREMENT: Internet
# =============================================================================
function Test-InternetConnectivity {
    Write-Step 'Requirement [Internet] -- connectivity check'
    foreach ($h in @('api.github.com', 'github.com', '8.8.8.8', '1.1.1.1')) {
        try {
            if (Test-Connection -ComputerName $h -Count 1 -Quiet -ErrorAction SilentlyContinue) {
                Write-OK "Internet reachable via: $h"
                return
            }
        } catch { }
    }
    throw 'No internet connectivity. Check network settings and try again.'
}

# =============================================================================
# REQUIREMENT: PluggedIn
# =============================================================================
function Confirm-PowerPluggedIn {
    Write-Step 'Requirement [PluggedIn] -- AC power check'
    $battery = Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue
    if ($null -eq $battery) {
        Write-OK 'Desktop PC detected -- AC power guaranteed.'
        return
    }
    # BatteryStatus: 1=Discharging, 2=AC, 3=Fully Charged, 6=Charging, 7=Charging+High
    Assert-Condition ($battery.BatteryStatus -in @(2, 3, 6, 7)) `
        "Laptop is on battery power (BatteryStatus=$($battery.BatteryStatus)). Plug in AC adapter and retry."
    Write-OK "AC power confirmed (BatteryStatus=$($battery.BatteryStatus))."
}

# =============================================================================
# DOWNLOAD: WinDefCtl
# =============================================================================
function Get-WinDefCtl([string]$DestDir) {
    Write-Step 'Downloading WinDefCtl (UI Automation tool for Tamper Protection)'

    $toolDir = Join-Path $DestDir 'WinDefCtl'
    if (-not (Test-Path $toolDir)) { New-Item -ItemType Directory -Path $toolDir -Force | Out-Null }

    $exePath = Join-Path $toolDir 'WinDefCtl.exe'
    $ps1Path = Join-Path $toolDir 'WinDefCtl.ps1'

    if (-not (Test-Path $exePath)) {
        try {
            $release = Get-LatestGitHubRelease -Owner $Script:Config.WinDefCtlOwner `
                                               -Repo  $Script:Config.WinDefCtlRepo
            # FIX: typo in original -- "releases assets" -> "release assets"
            $asset = $release.assets |
                     Where-Object { $_.name -eq 'WinDefCtl.exe' } |
                     Select-Object -First 1
            if ($asset) {
                Save-File -Url $asset.browser_download_url -Destination $exePath
            } else {
                Write-Warn 'WinDefCtl.exe not found in release assets.'
            }
        } catch {
            Write-Warn "Could not fetch WinDefCtl release: $_"
        }
    } else {
        Write-OK "WinDefCtl.exe already present: $exePath"
    }

    if (-not (Test-Path $exePath) -and -not (Test-Path $ps1Path)) {
        $rawUrl = "https://raw.githubusercontent.com/$($Script:Config.WinDefCtlOwner)" +
                  "/$($Script:Config.WinDefCtlRepo)/main/WinDefCtl/WinDefCtl.ps1"
        try {
            Save-File -Url $rawUrl -Destination $ps1Path
            Write-OK 'WinDefCtl PowerShell fallback downloaded.'
        } catch {
            Write-Warn "WinDefCtl.ps1 also unavailable: $_"
        }
    }

    if (Test-Path $exePath) { Write-OK 'Using WinDefCtl.exe'; return $exePath }
    if (Test-Path $ps1Path) { Write-OK 'Using WinDefCtl.ps1'; return $ps1Path }

    Write-Warn 'WinDefCtl could not be downloaded -- Tamper Protection step will be skipped.'
    Write-Warn 'If installation fails, disable Tamper Protection manually:'
    Write-Warn '  Windows Security -> Virus & threat protection -> Manage settings -> Tamper Protection -> Off'
    # FIX: return empty string instead of $null so [string] typed callers receive ''
    # rather than $null being coerced unexpectedly under StrictMode.
    return ''
}

# =============================================================================
# DOWNLOAD: AtlasOS playbook
# =============================================================================
function Get-AtlasPlaybook([string]$DestDir) {
    Write-Step 'Downloading AtlasOS playbook (.apbx)'
    $release = Get-LatestGitHubRelease -Owner $Script:Config.AtlasOwner `
                                       -Repo  $Script:Config.AtlasRepo
    Write-Warn "Latest AtlasOS release: $($release.tag_name)"

    $asset = $release.assets | Where-Object { $_.name -like '*.apbx' } | Select-Object -First 1
    if (-not $asset) {
        # FIX: throw with string concatenation (+) silently drops the second operand in some
        # PS5 error paths. Use a single expandable string instead.
        throw "No .apbx asset found in release $($release.tag_name). Check: https://github.com/Atlas-OS/Atlas/releases"
    }

    $dest = Join-Path $DestDir $asset.name
    if (Test-Path $dest) { Write-OK "Already downloaded: $($asset.name)"; return $dest }

    Save-File -Url $asset.browser_download_url -Destination $dest
    return $dest
}

# =============================================================================
# DOWNLOAD: trusted-uninstaller-cli
# =============================================================================
function Get-TrustedUninstallerCLI([string]$DestDir) {
    Write-Step 'Downloading trusted-uninstaller-cli'
    $release = Get-LatestGitHubRelease -Owner $Script:Config.CLIOwner `
                                       -Repo  $Script:Config.CLIRepo
    Write-Warn "Latest CLI release: $($release.tag_name)"

    $asset = $release.assets |
             Where-Object { $_.name -like '*CLI-Standalone*' -or $_.name -like '*CLI*.zip' } |
             Select-Object -First 1

    if (-not $asset) {
        throw "CLI archive not found in release $($release.tag_name)."
    }

    $zipPath    = Join-Path $DestDir $asset.name
    $extractDir = Join-Path $DestDir 'CLI'

    if (-not (Test-Path $zipPath)) {
        Save-File -Url $asset.browser_download_url -Destination $zipPath
    } else {
        Write-OK "Already downloaded: $($asset.name)"
    }

    if (-not (Test-Path $extractDir)) {
        Write-Warn 'Extracting CLI...'
        Expand-Archive -Path $zipPath -DestinationPath $extractDir -Force
        Write-OK 'CLI extracted.'
    }

    $cliExe = Get-ChildItem -Path $extractDir -Filter $Script:Config.CLIExeName `
                            -Recurse -ErrorAction SilentlyContinue |
              Select-Object -First 1 -ExpandProperty FullName

    if (-not $cliExe) {
        throw "$($Script:Config.CLIExeName) not found in $extractDir"
    }
    Write-OK "CLI executable: $cliExe"
    return $cliExe
}

# =============================================================================
# GET ACTIVE INTERACTIVE USER
# Uses fixed-width column parsing (query session output is position-based)
# =============================================================================
function Get-ActiveSessionUser {
    try {
        $raw = & query session 2>$null
        if ($raw -and $raw.Count -gt 1) {
            foreach ($line in ($raw | Select-Object -Skip 1)) {
                if ($line -notmatch 'Active') { continue }
                if ($line.Length -ge 29) {
                    $username = $line.Substring(19, [Math]::Min(10, $line.Length - 19)).Trim()
                    if ($username -and $username -notmatch '^\d+$') {
                        Write-Warn "Active session user detected: $username"
                        return $username
                    }
                }
            }
        }
    } catch {
        Write-Warn "query session failed: $_"
    }

    $owner = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    $owner = $owner -replace '^.*\\', ''
    Write-Warn "Falling back to current user: $owner"
    return $owner
}

# =============================================================================
# RUN WinDefCtl VIA TASK SCHEDULER
# Runs in interactive user context -- required for UI Automation.
# Output is captured through a shared temp file in the PUBLIC folder
# (avoids user/admin %TEMP% mismatch).
# =============================================================================
function Invoke-WinDefCtlAsUser {
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$ToolPath,
        [Parameter(Mandatory)][string]$SubCommand,
        [Parameter(Mandatory)][string]$AsUser,
        [Parameter(Mandatory)][bool]  $IsPs1
    )

    $taskName = "AtlasWinDefCtl_$([System.Guid]::NewGuid().ToString('N').Substring(0,8))"
    $outFile  = "C:\Users\Public\$taskName.txt"

    # FIX: original code had two separate if/else blocks that both assigned $execCommand
    # and $execArguments. The second block always overwrote the first, making the else
    # branch of the first block dead code. Collapsed into a single conditional.
    $execCommand = 'cmd.exe'
    if ($IsPs1) {
        $execArguments = "/c powershell.exe -NonInteractive -WindowStyle Hidden " +
                         "-ExecutionPolicy Bypass -File `"$ToolPath`" $SubCommand " +
                         "> `"$outFile`" 2>&1"
    } else {
        $execArguments = "/c `"`"$ToolPath`" $SubCommand`" > `"$outFile`" 2>&1"
    }

    # Escape XML special characters in the argument string
    $xmlArguments = $execArguments -replace '&', '&amp;' `
                                   -replace '<', '&lt;'  `
                                   -replace '>', '&gt;'  `
                                   -replace '"', '&quot;'

    $taskXml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.3" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo><Description>AtlasOS WinDefCtl helper task</Description></RegistrationInfo>
  <Triggers/>
  <Principals>
    <Principal id="Author">
      <UserId>$AsUser</UserId>
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <ExecutionTimeLimit>PT2M</ExecutionTimeLimit>
    <Priority>4</Priority>
    <Hidden>true</Hidden>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$execCommand</Command>
      <Arguments>$xmlArguments</Arguments>
    </Exec>
  </Actions>
</Task>
"@

    $xmlFile = "C:\Users\Public\$taskName.xml"
    try {
        # schtasks /XML requires UTF-16 LE with BOM; System.Text.Encoding::Unicode provides exactly that
        [System.IO.File]::WriteAllText($xmlFile, $taskXml, [System.Text.Encoding]::Unicode)

        & schtasks /Create /TN $taskName /XML $xmlFile /F 2>$null | Out-Null
        & schtasks /Run    /TN $taskName                           2>$null | Out-Null

        $deadline  = (Get-Date).AddSeconds($Script:Config.TaskWaitSec)
        $lastState = ''
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 1
            $queryOut = & schtasks /Query /TN $taskName /FO LIST 2>$null
            # FIX: Where-Object can return an array when output is localised or multi-line.
            # Select-Object -First 1 ensures we always get a single string before splitting.
            $statLine  = $queryOut | Where-Object { $_ -match '^Status:' } | Select-Object -First 1
            $lastState = if ($statLine) { ($statLine -split ':\s*', 2)[1].Trim() } else { '' }
            if ($lastState -notmatch 'Running') { break }
        }
        Write-Warn "Task final state: $lastState"

    } finally {
        & schtasks /Delete /TN $taskName /F 2>$null | Out-Null
        Remove-Item $xmlFile -Force -ErrorAction SilentlyContinue
    }

    $output = ''
    if (Test-Path $outFile) {
        $raw = Get-Content $outFile -Raw -ErrorAction SilentlyContinue
        $output = if ($null -ne $raw) { $raw.Trim() } else { '' }
        Remove-Item $outFile -Force -ErrorAction SilentlyContinue
    }
    return $output
}

# =============================================================================
# REQUIREMENT [DefenderToggled] Step A: Tamper Protection OFF
# =============================================================================
function Disable-TamperProtectionViaUIA([string]$WinDefCtlPath) {
    Write-Step 'Requirement [DefenderToggled] Step A -- Tamper Protection via UI Automation'

    if ([string]::IsNullOrEmpty($WinDefCtlPath) -or -not (Test-Path $WinDefCtlPath)) {
        Write-Warn 'WinDefCtl not available -- skipping Tamper Protection automation.'
        Write-Warn 'If installation fails, disable Tamper Protection manually:'
        Write-Warn '  Windows Security -> Virus & threat protection ->'
        Write-Warn '  Manage settings -> Tamper Protection -> Off'
        return
    }

    $tpStatus = (Get-CimInstance -Namespace 'root\Microsoft\Windows\Defender' `
                                 -ClassName 'MSFT_MpComputerStatus' `
                                 -ErrorAction SilentlyContinue).IsTamperProtected
    if ($tpStatus -eq $false) {
        Write-OK 'Tamper Protection is already OFF (confirmed via WMI).'
        return
    }

    $isPs1 = $WinDefCtlPath.EndsWith('.ps1')
    $user  = Get-ActiveSessionUser
    Write-Warn "Running WinDefCtl as user: $user"

    Write-Warn 'Querying Tamper Protection status...'
    $statusOut = Invoke-WinDefCtlAsUser -ToolPath   $WinDefCtlPath `
                                        -SubCommand 'tp status'    `
                                        -AsUser     $user          `
                                        -IsPs1      $isPs1
    Write-Warn "WinDefCtl status output: $statusOut"

    if ($statusOut -match 'OFF|Disabled|: *0|already') {
        Write-OK 'Tamper Protection is already OFF.'
        return
    }

    Write-Warn 'Disabling Tamper Protection via UI Automation...'
    Invoke-WinDefCtlAsUser -ToolPath   $WinDefCtlPath `
                           -SubCommand 'tp off'        `
                           -AsUser     $user           `
                           -IsPs1      $isPs1 | Out-Null

    Write-Warn 'Waiting for UI change to apply (6 seconds)...'
    Start-Sleep -Seconds 6

    $tpAfter = (Get-CimInstance -Namespace 'root\Microsoft\Windows\Defender' `
                                -ClassName 'MSFT_MpComputerStatus' `
                                -ErrorAction SilentlyContinue).IsTamperProtected
    if ($tpAfter -eq $false) {
        Write-OK 'Tamper Protection successfully disabled (WMI confirmed).'
    } else {
        Write-Warn "Tamper Protection state after toggle: IsTamperProtected=$tpAfter"
        Write-Warn 'Continuing -- installation will attempt to proceed.'
    }
}

# =============================================================================
# REQUIREMENT [DefenderToggled] Step B: Real-Time Protection OFF
# =============================================================================
function Disable-DefenderRealTimeProtection {
    Write-Step 'Requirement [DefenderToggled] Step B -- Real-Time Protection'

    $defSvc = Get-Service -Name WinDefend -ErrorAction SilentlyContinue
    if ($null -eq $defSvc -or $defSvc.Status -ne 'Running') {
        Write-OK 'WinDefend service is not running -- RTP already inactive.'
        return
    }

    try {
        Set-MpPreference -DisableRealtimeMonitoring $true -ErrorAction Stop
        Write-OK 'Real-Time Protection disabled via Set-MpPreference.'
        return
    } catch {
        Write-Warn "Set-MpPreference failed: $($_.Exception.Message)"
    }

    Write-Warn 'Applying registry-based RTP disable...'
    $regBase = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender'
    $regRTP  = "$regBase\Real-Time Protection"
    foreach ($path in @($regBase, $regRTP)) {
        if (-not (Test-Path $path)) { New-Item -Path $path -Force | Out-Null }
    }
    Set-ItemProperty -Path $regBase -Name 'DisableAntiSpyware'       -Value 1 -Type DWord -Force
    Set-ItemProperty -Path $regBase -Name 'DisableRealtimeMonitoring' -Value 1 -Type DWord -Force
    Set-ItemProperty -Path $regRTP  -Name 'DisableRealtimeMonitoring' -Value 1 -Type DWord -Force
    Write-OK 'Registry: DisableRealtimeMonitoring=1 applied.'

    try {
        & sc.exe config WinDefend start= disabled 2>$null | Out-Null
        & sc.exe stop   WinDefend                2>$null | Out-Null
        Write-OK 'WinDefend service stopped and disabled.'
    } catch {
        Write-Warn "Could not stop WinDefend service: $_"
    }
}

# =============================================================================
# REQUIREMENT: NoAntivirus
# =============================================================================
function Assert-NoThirdPartyAntivirus {
    Write-Step 'Requirement [NoAntivirus] -- checking for third-party AV'

    $avProducts = Get-CimInstance -Namespace 'root\SecurityCenter2' `
                                  -ClassName  'AntiVirusProduct'    `
                                  -ErrorAction SilentlyContinue |
        Where-Object { $_.displayName -notmatch 'Windows Defender|Microsoft Defender' }

    if ($avProducts) {
        $names = ($avProducts | ForEach-Object { $_.displayName }) -join ', '
        # FIX: original used string concatenation (+) inside throw which silently
        # drops the second operand in some PS5 error-handling paths.
        # Use a single expandable string with `n for the newline.
        throw "Third-party antivirus detected: $names`nPlease uninstall it before running AtlasOS installation."
    }
    Write-OK 'No third-party antivirus detected.'
}

# =============================================================================
# REQUIREMENT: NoPendingUpdates
# =============================================================================
function Assert-NoPendingWindowsUpdates {
    Write-Step 'Requirement [NoPendingUpdates] -- checking and installing Windows Updates'

    $rebootNeeded = $false

    try {
        $session  = New-Object -ComObject Microsoft.Update.Session
        $searcher = $session.CreateUpdateSearcher()
        $results  = $searcher.Search('IsInstalled=0 and IsHidden=0')
        $count    = $results.Updates.Count

        if ($count -eq 0) {
            Write-OK 'No pending Windows Updates.'
            return
        }

        Write-Warn "$count update(s) pending -- downloading..."
        $dl         = $session.CreateUpdateDownloader()
        $dl.Updates = $results.Updates
        $dl.Download() | Out-Null

        Write-Warn 'Installing updates...'
        $inst         = $session.CreateUpdateInstaller()
        $inst.Updates = $results.Updates
        $result       = $inst.Install()

        $rebootNeeded = [bool]$result.RebootRequired
        Write-OK "Updates installed. ResultCode=$($result.ResultCode)"

    } catch {
        Write-Warn "COM update interface error: $($_.Exception.Message)"
        Write-Warn 'Falling back to PSWindowsUpdate module...'

        if (-not (Get-Module -ListAvailable -Name PSWindowsUpdate -ErrorAction SilentlyContinue)) {
            Write-Warn 'Installing PSWindowsUpdate module...'
            try {
                Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 `
                                        -Force -Scope AllUsers -ErrorAction Stop | Out-Null
                Install-Module -Name PSWindowsUpdate -Force -Scope AllUsers `
                               -SkipPublisherCheck -ErrorAction Stop | Out-Null
            } catch {
                Write-Warn "Could not install PSWindowsUpdate: $_"
                Write-Warn 'Please ensure Windows is fully updated before proceeding.'
                return
            }
        }

        Import-Module PSWindowsUpdate -Force -ErrorAction SilentlyContinue
        $pending = Get-WindowsUpdate -ErrorAction SilentlyContinue
        if ($pending -and $pending.Count -gt 0) {
            $installResult = Install-WindowsUpdate -AcceptAll -IgnoreReboot -ErrorAction SilentlyContinue
            # FIX: original assigned an object (pipeline result) to $rebootNeeded which was
            # typed as $false (bool). Cast to [bool] explicitly for correct truthiness.
            $rebootNeeded = [bool](
                $installResult | Where-Object { $_.RebootRequired } | Select-Object -First 1
            )
        } else {
            Write-OK 'No pending updates (PSWindowsUpdate).'
        }
    }

    if ($rebootNeeded) {
        throw 'REBOOT_REQUIRED: A reboot is needed to complete Windows Updates. Please restart and run the script again.'
    }
    Write-OK 'All Windows Updates are installed.'
}

# =============================================================================
# REQUIREMENT: UCPDDisabled
# =============================================================================
function Disable-UCPD {
    Write-Step 'Requirement [UCPDDisabled] -- disabling UCPD'

    $svcPath = 'HKLM:\SYSTEM\CurrentControlSet\Services\UCPD'
    if (Test-Path $svcPath) {
        Set-ItemProperty -Path $svcPath -Name 'Start' -Value 4 -Type DWord -Force
        Write-OK 'UCPD service registry: Start=4 (Disabled).'
    } else {
        Write-Warn 'UCPD service registry key not found (may not exist on this build).'
    }

    $gpoPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\UCPD'
    if (-not (Test-Path $gpoPath)) { New-Item -Path $gpoPath -Force | Out-Null }
    Set-ItemProperty -Path $gpoPath -Name 'Disabled' -Value 1 -Type DWord -Force
    Write-OK 'UCPD Group Policy registry: Disabled=1.'

    $svc = Get-Service -Name UCPD -ErrorAction SilentlyContinue
    if ($svc) {
        if ($svc.Status -eq 'Running') {
            Stop-Service -Name UCPD -Force -ErrorAction SilentlyContinue
            Write-OK 'UCPD service stopped.'
        }
        & sc.exe config UCPD start= disabled 2>$null | Out-Null
        Write-OK 'UCPD service set to Disabled.'
    } else {
        Write-Warn 'UCPD service not found (already removed or not applicable).'
    }
}

# =============================================================================
# EXTRACT PLAYBOOK (apbx = password-protected ZIP, password: malte)
# =============================================================================
function Expand-Playbook([string]$ApbxPath, [string]$DestDir, [string]$SevenZipExe) {
    Write-Step 'Extracting playbook.apbx'

    $playbookDir = Join-Path $DestDir 'Playbook'
    if (Test-Path $playbookDir) {
        Write-OK "Playbook already extracted: $playbookDir"
        return $playbookDir
    }

    New-Item -ItemType Directory -Path $playbookDir -Force | Out-Null
    Write-Warn "Extracting with password '$($Script:Config.PlaybookPassword)'..."

    # FIX: original contained backtick escapes before -o and -p inside a double-quoted string
    # (e.g. `-o`"path`"). Inside a double-quoted PS string, a backtick before a regular letter
    # is passed through literally, so 7-Zip received the argument starting with a backtick
    # character instead of the bare flag, causing an "unknown switch" error.
    # Correct form: -o"path" with no backtick before the flag letter.
    $exitCode = (Start-Process -FilePath $SevenZipExe `
                               -ArgumentList "x `"$ApbxPath`" -o`"$playbookDir`" -p$($Script:Config.PlaybookPassword) -y" `
                               -NoNewWindow -PassThru -Wait).ExitCode

    if ($exitCode -ne 0) {
        throw "7-Zip extraction failed with exit code $exitCode for: $ApbxPath"
    }
    Write-OK "Playbook extracted to: $playbookDir"
    return $playbookDir
}

# =============================================================================
# RUN ATLAS INSTALLATION
# =============================================================================
function Start-AtlasInstall([string]$CliExe, [string]$PlaybookDir) {
    Write-Step 'Starting AtlasOS silent installation'

    Write-Host ''
    Write-Host "  CLI      : $CliExe"      -ForegroundColor White
    Write-Host "  Playbook : $PlaybookDir" -ForegroundColor White
    Write-Host ''
    Write-Warn 'This process will take several minutes and may reboot the system.'

    # Do NOT use -NoNewWindow: CLI may need its own console context
    $proc = Start-Process -FilePath     $CliExe              `
                          -ArgumentList "`"$PlaybookDir`""   `
                          -PassThru -Wait

    if ($proc.ExitCode -ne 0) {
        throw "TrustedUninstaller.CLI exited with code $($proc.ExitCode). Check log at: $Script:LogFile"
    }
    Write-OK 'AtlasOS installation completed successfully.'
}

# =============================================================================
# MAIN
# =============================================================================
function Main {
    $workDir = $Script:Config.WorkDir
    if (-not (Test-Path $workDir)) { New-Item -ItemType Directory -Path $workDir -Force | Out-Null }

    # FIX: original used Unicode box-drawing characters (╔ ║ ╚ etc.) which render as
    # garbage in PS5 consoles running code page 437 or 1251. Replaced with plain ASCII.
    Write-Host ''
    Write-Host 'o==========================================================o' -ForegroundColor Magenta
    Write-Host '|     AtlasOS Autonomous Silent Installer  v3.0            |' -ForegroundColor Magenta
    Write-Host '|     All Requirements handled automatically                |' -ForegroundColor Magenta
    Write-Host 'o==========================================================o' -ForegroundColor Magenta
    Write-Host ''
    Write-OK "Work directory : $workDir"
    Write-OK "Log file       : $Script:LogFile"

    Assert-SupportedWindowsBuild
    Test-InternetConnectivity
    Confirm-PowerPluggedIn

    $winDefCtlPath = Get-WinDefCtl             -DestDir $workDir
    $apbxPath      = Get-AtlasPlaybook         -DestDir $workDir
    $cliExe        = Get-TrustedUninstallerCLI -DestDir $workDir
    $sevenZip      = Find-Or-Get7Zip           -DestDir $workDir

    Disable-TamperProtectionViaUIA -WinDefCtlPath $winDefCtlPath
    Disable-DefenderRealTimeProtection
    Assert-NoThirdPartyAntivirus
    Assert-NoPendingWindowsUpdates
    Disable-UCPD

    $playbookDir = Expand-Playbook -ApbxPath    $apbxPath `
                                   -DestDir     $workDir  `
                                   -SevenZipExe $sevenZip

    Start-AtlasInstall -CliExe $cliExe -PlaybookDir $playbookDir

    Write-Host ''
    Write-Host 'o=========================================================o' -ForegroundColor Green
    Write-Host '  AtlasOS installation complete. Please reboot now.        ' -ForegroundColor Green
    Write-Host "  Log saved to: $Script:LogFile" -ForegroundColor Green
    Write-Host 'o=========================================================o' -ForegroundColor Green
}

# =============================================================================
# ENTRY POINT
# =============================================================================
try {
    Main
} catch {
    Write-Host ''
    Write-Fail "FATAL: $_"
    Write-Fail "Installation aborted. Check log: $Script:LogFile"
    exit 1
}
