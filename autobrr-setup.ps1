# ==============================================================================
# autobrr Windows Auto-Installer, Upgrader & Startup Setup
# Compatible with Windows PowerShell 5.1+ and PowerShell 7+ (irm ... | iex safe)
# ==============================================================================

& {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $OriginalProgressPreference = $ProgressPreference

    # Configuration
    $InstallDir = 'C:\autobrr'
    $TaskName   = 'autobrr_background_service'
    $ApiUrl     = 'https://api.github.com/repos/autobrr/autobrr/releases/latest'
    $TempRoot   = Join-Path ([System.IO.Path]::GetTempPath()) ("autobrr-setup-" + [guid]::NewGuid().ToString('N'))
    $StageDir   = Join-Path $TempRoot 'extracted'

    function Write-Step ([string]$Message) {
        Write-Host "[INFO] $Message" -ForegroundColor Cyan
    }

    function Write-Success ([string]$Message) {
        Write-Host "[OK]   $Message" -ForegroundColor Green
    }

    function Invoke-WithRetry {
        param(
            [Parameter(Mandatory)][scriptblock]$Action,
            [Parameter(Mandatory)][string]$Description,
            [int]$MaxAttempts = 3,
            [int]$DelaySeconds = 2
        )
        for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
            try {
                return (& $Action)
            } catch {
                if ($attempt -eq $MaxAttempts) {
                    throw "$Description failed after $MaxAttempts attempts: $($_.Exception.Message)"
                }
                Write-Host "[WARN] $Description failed (attempt $attempt/$MaxAttempts). Retrying in ${DelaySeconds}s..." -ForegroundColor Yellow
                Start-Sleep -Seconds $DelaySeconds
            }
        }
    }

    try {
        # 1. Enforce Administrator Privileges (returns cleanly without closing interactive shell on iex)
        $CurrentIdentity  = [Security.Principal.WindowsIdentity]::GetCurrent()
        $CurrentPrincipal = New-Object Security.Principal.WindowsPrincipal($CurrentIdentity)
        if (-not $CurrentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            Write-Warning "Administrator privileges are required. Right-click PowerShell and select 'Run as Administrator'."
            $global:LASTEXITCODE = 1
            return
        }

        # 2. Detect OS Architecture (handles 32-bit PowerShell host on 64-bit Windows)
        $ArchEnv  = [Environment]::GetEnvironmentVariable('PROCESSOR_ARCHITECTURE')
        $Wow64Env = [Environment]::GetEnvironmentVariable('PROCESSOR_ARCHITEW6432')
        $OsArch = if ($ArchEnv -eq 'ARM64' -or $Wow64Env -eq 'ARM64') {
            'windows_arm64'
        } elseif ([Environment]::Is64BitOperatingSystem) {
            'windows_x86_64'
        } else {
            throw "32-bit Windows is not supported by autobrr."
        }

        # 3. Enforce TLS 1.2+ and suppress PowerShell 5.1 byte-stream progress overhead
        $ProgressPreference = 'SilentlyContinue'
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

        $GithubHeaders = @{
            'User-Agent' = 'autobrr-windows-installer/2.0'
            'Accept'     = 'application/vnd.github+json'
        }

        # 4. Fetch Latest Release Metadata from GitHub
        Write-Step "Querying GitHub for the latest autobrr release ($OsArch)..."
        $Release = Invoke-WithRetry -Description "GitHub API release lookup" -Action {
            $irmParams = @{
                Uri     = $ApiUrl
                Headers = $GithubHeaders
            }
            if ($PSVersionTable.PSVersion.Major -lt 6) {
                $irmParams['UseBasicParsing'] = $true
            }
            Invoke-RestMethod @irmParams
        }

        if (-not $Release -or -not $Release.PSObject.Properties['assets'] -or -not $Release.assets) {
            throw "GitHub API returned an empty or invalid release payload."
        }

        $VersionTag = if ($Release.PSObject.Properties['tag_name'] -and $Release.tag_name) {
            [string]$Release.tag_name
        } else {
            'latest'
        }

        # Select ONLY the headless CLI archive (excludes autobrr-desktop and .msi files)
        # Wrapped in @(...) to prevent single-object scalar indexing issues in Windows PowerShell 5.1
        $MatchingAssets = @(
            $Release.assets |
                Where-Object { $_.name -match "^autobrr_(?!desktop).*_${OsArch}\.(zip|tar\.gz)$" } |
                Sort-Object { if ($_.name -match '\.zip$') { 0 } else { 1 } }
        )

        if ($MatchingAssets.Count -eq 0) {
            $AvailableNames = ($Release.assets | ForEach-Object { $_.name }) -join ', '
            throw "Could not find a headless $OsArch (.zip or .tar.gz) release in $VersionTag. Assets found: $AvailableNames"
        }

        $Asset       = $MatchingAssets | Select-Object -First 1
        $FileName    = [string]$Asset.name
        $DownloadUrl = [string]$Asset.browser_download_url

        if ([string]::IsNullOrWhiteSpace($DownloadUrl)) {
            throw "Asset '$FileName' is missing browser_download_url."
        }

        # 5. Download Archive to Isolated Temp Staging Directory
        New-Item -Path $TempRoot -ItemType Directory -Force | Out-Null
        New-Item -Path $StageDir -ItemType Directory -Force | Out-Null
        $ArchivePath = Join-Path $TempRoot $FileName

        Write-Step "Downloading $FileName ($VersionTag)..."
        Invoke-WithRetry -Description "Archive download ($FileName)" -Action {
            $iwrParams = @{
                Uri     = $DownloadUrl
                OutFile = $ArchivePath
                Headers = @{ 'User-Agent' = 'autobrr-windows-installer/2.0' }
            }
            if ($PSVersionTable.PSVersion.Major -lt 6) {
                $iwrParams['UseBasicParsing'] = $true
            }
            Invoke-WebRequest @iwrParams
        } | Out-Null

        if (-not (Test-Path -LiteralPath $ArchivePath) -or (Get-Item -LiteralPath $ArchivePath).Length -le 0) {
            throw "Downloaded file '$ArchivePath' is missing or zero bytes."
        }

        # 6. Verify SHA-256 Checksum Against GitHub Asset Digest
        if ($Asset.PSObject.Properties['digest'] -and $Asset.digest -match '^sha256:([a-fA-F0-9]{64})$') {
            $ExpectedHash = $Matches[1].ToLowerInvariant()
            $ActualHash   = (Get-FileHash -LiteralPath $ArchivePath -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($ActualHash -ne $ExpectedHash) {
                throw "SHA-256 mismatch for '$FileName'. Expected: $ExpectedHash | Actual: $ActualHash"
            }
            Write-Success "Verified SHA-256 digest ($ActualHash)."
        }

        # 7. Extract to Staging First (protects existing installation if extraction fails)
        Write-Step "Extracting $FileName to temporary staging area..."
        if ($FileName -match '\.zip$') {
            Expand-Archive -LiteralPath $ArchivePath -DestinationPath $StageDir -Force
        } elseif ($FileName -match '\.tar\.gz$') {
            $TarCmd = Get-Command 'tar.exe' -ErrorAction SilentlyContinue
            if (-not $TarCmd) {
                throw "tar.exe was not found on this machine to extract '$FileName'."
            }
            & $TarCmd.Source -xzf $ArchivePath -C $StageDir
            if ($LASTEXITCODE -ne 0) {
                throw "tar.exe extraction failed with exit code $LASTEXITCODE."
            }
        } else {
            throw "Unsupported archive extension on '$FileName'."
        }

        $StagedExe = Get-ChildItem -LiteralPath $StageDir -Filter 'autobrr.exe' -File -Recurse | Select-Object -First 1
        if (-not $StagedExe) {
            throw "Archive '$FileName' extracted, but 'autobrr.exe' was not found inside."
        }

        $SourceBundleDir = $StagedExe.DirectoryName
        Get-ChildItem -LiteralPath $SourceBundleDir -Filter '*.exe' -File | Unblock-File -ErrorAction SilentlyContinue

        # 8. Stop Existing Task & Process Before Overwriting Binaries (Safe Re-runs & Upgrades)
        $ExistingTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($ExistingTask -and $ExistingTask.State -eq 'Running') {
            Write-Step "Stopping running scheduled task '$TaskName'..."
            Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        }

        $TargetExePath = Join-Path $InstallDir 'autobrr.exe'
        $RunningProcs = @(
            Get-Process -Name 'autobrr' -ErrorAction SilentlyContinue | Where-Object {
                try {
                    (-not $_.Path) -or ($_.Path -ieq $TargetExePath)
                } catch {
                    $true
                }
            }
        )

        if ($RunningProcs.Count -gt 0) {
            Write-Step "Stopping existing autobrr.exe process to release file lock..."
            $RunningProcs | Stop-Process -Force -ErrorAction SilentlyContinue
            for ($i = 0; $i -lt 20; $i++) {
                if (-not (Get-Process -Name 'autobrr' -ErrorAction SilentlyContinue)) { break }
                Start-Sleep -Milliseconds 500
            }
        }

        if (Get-Process -Name 'autobrr-desktop' -ErrorAction SilentlyContinue) {
            Write-Host "[WARN] 'autobrr-desktop' is currently running and may conflict with port 7474." -ForegroundColor Yellow
        }

        # 9. Deploy Binaries to $InstallDir (Preserves config.toml, autobrr.db, and logs)
        if (-not (Test-Path -LiteralPath $InstallDir)) {
            Write-Step "Creating installation directory at $InstallDir..."
            New-Item -Path $InstallDir -ItemType Directory -Force | Out-Null
        }

        Remove-Item -Path (Join-Path $InstallDir 'autobrr-desktop*.msi') -Force -ErrorAction SilentlyContinue
        Remove-Item -Path "$env:TEMP\autobrr-desktop*.msi" -Force -ErrorAction SilentlyContinue

        Write-Step "Deploying binaries to $InstallDir..."
        Copy-Item -Path (Join-Path $SourceBundleDir '*') -Destination $InstallDir -Recurse -Force

        if (-not (Test-Path -LiteralPath $TargetExePath)) {
            throw "Deployment verification failed: '$TargetExePath' is missing."
        }

        # 10. Register Hardened Scheduled Task
        Write-Step "Configuring Windows Scheduled Task '$TaskName'..."

        $ActionParams = @{
            Execute          = $TargetExePath
            WorkingDirectory = $InstallDir
            Argument         = "--config `"$InstallDir`""
        }
        $Action = New-ScheduledTaskAction @ActionParams

        $Trigger = New-ScheduledTaskTrigger -AtStartup

        $PrincipalParams = @{
            UserId    = 'NT AUTHORITY\SYSTEM'
            LogonType = 'ServiceAccount'
            RunLevel  = 'Highest'
        }
        $Principal = New-ScheduledTaskPrincipal @PrincipalParams

        $SettingsParams = @{
            AllowStartIfOnBatteries    = $true
            DontStopIfGoingOnBatteries = $true
            StartWhenAvailable         = $true
            DontStopOnIdleEnd          = $true
            ExecutionTimeLimit         = [TimeSpan]::Zero
            MultipleInstances          = 'IgnoreNew'
            RestartCount               = 3
            RestartInterval            = (New-TimeSpan -Minutes 1)
        }
        $Settings = New-ScheduledTaskSettingsSet @SettingsParams

        $RegisterParams = @{
            TaskName  = $TaskName
            Action    = $Action
            Trigger   = $Trigger
            Principal = $Principal
            Settings  = $Settings
            Force     = $true
        }
        Register-ScheduledTask @RegisterParams | Out-Null

        # 11. Start Service and Poll Task + Process + TCP Port Readiness
        Write-Step "Starting '$TaskName' and waiting for HTTP listener..."
        Start-ScheduledTask -TaskName $TaskName

        $ConfigPath = Join-Path $InstallDir 'config.toml'
        $Port       = 7474
        $ProbeHost  = '127.0.0.1'
        $IsHealthy  = $false

        $Deadline = (Get-Date).AddSeconds(15)
        while ((Get-Date) -lt $Deadline) {
            Start-Sleep -Milliseconds 500

            if (Test-Path -LiteralPath $ConfigPath) {
                $ConfigRaw = Get-Content -LiteralPath $ConfigPath -Raw -ErrorAction SilentlyContinue
                if ($ConfigRaw -match '(?m)^\s*port\s*=\s*(\d+)') {
                    $Port = [int]$Matches[1]
                }
                if ($ConfigRaw -match '(?m)^\s*host\s*=\s*"([^"]+)"') {
                    $ConfiguredHost = $Matches[1].Trim()
                    if ($ConfiguredHost -and $ConfiguredHost -notin @('0.0.0.0', '::', '[::]')) {
                        $ProbeHost = $ConfiguredHost
                    }
                }
            }

            $TaskNow = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
            $ProcNow = Get-Process -Name 'autobrr' -ErrorAction SilentlyContinue

            if ($TaskNow -and $TaskNow.State -eq 'Running' -and $ProcNow) {
                $TcpClient = New-Object System.Net.Sockets.TcpClient
                try {
                    $AsyncResult = $TcpClient.BeginConnect($ProbeHost, $Port, $null, $null)
                    if ($AsyncResult.AsyncWaitHandle.WaitOne(500, $false) -and $TcpClient.Connected) {
                        $IsHealthy = $true
                        break
                    }
                } catch {
                    # Wait for web listener initialization
                } finally {
                    try { $TcpClient.Close() } catch {}
                }
            }
        }

        if (-not $IsHealthy) {
            $FailedTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
            $TaskState  = if ($FailedTask) { $FailedTask.State } else { 'Missing' }
            $TaskInfo   = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction SilentlyContinue
            $HexResult  = if ($TaskInfo) { '0x{0:X8}' -f ($TaskInfo.LastTaskResult -band 0xFFFFFFFFL) } else { 'Unknown' }
            throw "autobrr did not pass health checks within 15s (Task State: $TaskState, LastTaskResult: $HexResult). Check '$ConfigPath' or Task Scheduler history."
        }

        Write-Host ""
        Write-Host "=====================================================================" -ForegroundColor Green
        Write-Host " SUCCESS: autobrr $VersionTag is installed and running." -ForegroundColor Green
        Write-Host "=====================================================================" -ForegroundColor Green
        Write-Host "Installation Path : $InstallDir"
        Write-Host "Config Location   : $ConfigPath"
        Write-Host "Scheduled Task    : $TaskName (State: Running, Crash Auto-Restart: On)"
        Write-Host "Web Interface     : http://${ProbeHost}:${Port}"
        Write-Host ""

    } catch {
        Write-Host ""
        Write-Host "[ERROR] autobrr setup failed: $($_.Exception.Message)" -ForegroundColor Red
        $global:LASTEXITCODE = 1
    } finally {
        $ProgressPreference = $OriginalProgressPreference
        if (Test-Path -LiteralPath $TempRoot) {
            Remove-Item -LiteralPath $TempRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
