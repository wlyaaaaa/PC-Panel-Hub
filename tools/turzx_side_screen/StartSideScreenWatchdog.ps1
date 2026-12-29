param(
    [string]$Root = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path,
    [string]$Port = "",
    [int]$IntervalMs = 3000,
    [ValidateRange(3000, 60000)][int]$SendTimeoutMs = 10000,
    [ValidateRange(100, 5000)][int]$DiffSendTimeoutMs = 900,
    [ValidateRange(1, 10)][int]$MaxConsecutiveSendFailures = 1,
    [int]$FullResyncEveryFrames = 900,
    [int]$PreviewIntervalSeconds = 45,
    [int64]$MaxStackLogBytes = 1048576,
    [int64]$MaxStreamLogBytes = 5242880,
    [int64]$MaxWatchdogLogBytes = 2097152,
    [ValidateRange(1, 32)][int]$LogBackupCount = 3,
    [ValidateRange(5, 120)][int]$StopStackTimeoutSeconds = 120,
    [ValidateRange(1, 30)][int]$StopProcessSnapshotTimeoutSeconds = 8,
    [int]$ResumeDelaySeconds = 8,
    [int]$PollSeconds = 2,
    [int]$HeartbeatStaleSeconds = 15,
    [ValidateRange(3000, 60000)][int]$HeartbeatMaxSendMs = 10000,
    [ValidateRange(3000, 120000)][int]$HeartbeatMaxElapsedMs = 12000,
    [ValidateRange(3000, 120000)][int]$HeartbeatMaxPeriodMs = 15000,
    [int]$HeartbeatStartupGraceSeconds = 150,
    [int]$MaxConsecutiveHeartbeatFailures = 3,
    [ValidateRange(2, 20)][int]$MaxConsecutiveSnapshotStaleHeartbeats = 5,
    [int]$MaxConsecutiveFailures = 3,
    [ValidateRange(10, 3600)][int]$FailureCircuitBreakerSeconds = 30,
    [ValidateRange(2, 20)][int]$TurzxSerialRecoveryFailureThreshold = 3,
    [ValidateRange(30, 3600)][int]$TurzxSerialRecoveryRetrySeconds = 300,
    [ValidateRange(5, 60)][int]$TurzxSerialRecoveryWaitSeconds = 20,
    [ValidateRange(5, 3600)][int]$HS2OverlayRetrySeconds = 30,
    [ValidateRange(5, 300)][int]$HS2ActiveRetrySeconds = 15,
    [ValidateRange(30, 3600)][int]$HS2ActiveSlowRetrySeconds = 60,
    [ValidateRange(10, 3600)][int]$HS2ActiveVerifySeconds = 30,
    [ValidateRange(10, 600)][int]$HS2SecondaryPromotionGraceSeconds = 30,
    [ValidateRange(30, 600)][int]$HS2LConnectRecoveryStartupGraceSeconds = 120,
    [ValidateRange(5, 60)][int]$HS2LConnectRecoveryRetrySeconds = 5,
    [ValidateRange(15, 300)][int]$HS2LConnectRecoveryGraceSeconds = 90,
    [ValidateRange(10, 300)][int]$WallpaperDisplayProbeSeconds = 15,
    [ValidateRange(15, 600)][int]$WallpaperDisplayStabilitySeconds = 30,
    [ValidateRange(300, 7200)][int]$WallpaperRenderRebindCooldownSeconds = 900,
    [ValidateRange(250, 10000)][int]$WallpaperRenderRebindGapMilliseconds = 1500,
    [ValidateRange(0, 255)][int]$ActiveBrightness = 255,
    [ValidateRange(1, 65535)][int]$LConnectServicePort = 11021,
    [switch]$HybridRefresh,
    [switch]$NoWindowPreservationPolicy,
    [switch]$NoPowerEvents
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot 'PanelDevicePolicy.ps1')
. (Join-Path $PSScriptRoot 'PanelMachinePowerPolicy.ps1')
$script:turzxPinnedPort = $Port
$script:turzxWaitingForPanel = $false
$script:turzxEndpointId = $null
$Port = Get-TurzxConfiguredPort -Root $Root -Port $Port

$Root = (Resolve-Path -LiteralPath $Root).Path
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $scriptDir "HiddenProcessLauncher.ps1")
. (Join-Path $scriptDir "SideScreenSleepPolicy.ps1")
$outDir = Join-Path $scriptDir "out"
$logPath = Join-Path $outDir "side-screen-watchdog.log"
$hs2UsbTopologyBindingPath = Join-Path $outDir "hs2-usb-topology-binding.json"
$hs2OwnerActionStatePath = Join-Path $outDir 'hs2-owner-action.json'
$hs2OverlaySnapshotPath = Join-Path $env:LOCALAPPDATA 'Packages\CA842C44-3611-4D66-BE9F-5B383BFCEE75_e7nve0azs1zfw\LocalState\live.snapshot.json'
$childPidPath = Join-Path $outDir "side-screen-stack-child.pid"
$watchdogPidPath = Join-Path $outDir "side-screen-watchdog.pid"
$pausedPath = Join-Path $outDir "side-screen-watchdog.paused"
$heartbeatPath = Join-Path $outDir "stream\stream-heartbeat.json"
$heartbeatPaths = @(
    $heartbeatPath,
    (Join-Path $outDir "stream\stream-heartbeat-a.json"),
    (Join-Path $outDir "stream\stream-heartbeat-b.json")
)
$stackStdoutPath = Join-Path $outDir "side-screen-stack.stdout.log"
$restartFlag = Join-Path $outDir "restart-on-start.flag"
$stackScript = Join-Path $scriptDir "StartSideScreenStack.ps1"
$stopScript = Join-Path $scriptDir "StopSideScreenStack.ps1"
$brightnessScript = Join-Path $scriptDir "SetTurzxBrightness.ps1"
$displayPowerPolicy = Join-Path $scriptDir "SideScreenDisplayPowerPolicy.ps1"
$activeRecoveryPolicy = Join-Path $scriptDir "HS2ActiveRecoveryPolicy.ps1"
$windowPreservationPolicy = Join-Path $scriptDir "WindowsDisplayWindowPolicy.ps1"
$overlayWatchdogPolicy = Join-Path $scriptDir "HS2OverlayWatchdogPolicy.ps1"
$startupWindowGuardScript = Join-Path $scriptDir "Invoke-HS2StartupWindowGuard.ps1"
$startupWindowGuardErrorPath = Join-Path $outDir "hs2-startup-window-guard.stderr.log"
$sleepReceiver = $null
$watchdogStartedUtc = [DateTime]::UtcNow
$script:hs2OverlayLastAttemptUtc = [DateTime]::MinValue
$script:hs2OverlayWasRunning = $false
$script:hs2DisplayStateActive = $false
$script:hs2DisplayStateDesiredActive = $false
$script:hs2NativeDisplayStateActive = $false
$script:hs2NativeStableSinceUtc = [DateTime]::MinValue
$script:hs2NativeLastAttemptUtc = [DateTime]::MinValue
$script:hs2SecondaryLastAttemptUtc = [DateTime]::MinValue
$script:hs2SecondaryPromotionFailures = 0
$script:hs2SecondaryStabilityWaitLogged = $false
$script:hs2SecondaryHoldLogged = $false
$script:hs2LConnectRecoveryAttempted = $false
$script:hs2LConnectRecoveryStartedUtc = [DateTime]::MinValue
$script:hs2LConnectRecoveryGraceLogged = $false
$script:hs2ControllerReadinessWaitReason = $null
$script:hs2DesktopPathWaitReason = $null
$script:hs2ActiveLastAttemptUtc = [DateTime]::MinValue
$script:hs2ActiveLastVerifiedUtc = [DateTime]::MinValue
$script:hs2ActiveConsecutiveFailures = 0
$script:hs2ActiveCurrentRetrySeconds = $HS2ActiveRetrySeconds
$script:hs2OverlayRebindRequired = $false
$script:hs2WindowGuardLastStatus = $null
$script:hs2WindowGuardLastFailure = $null
$script:vddWindowGuardLastStatus = $null
$script:vddWindowGuardLastFailure = $null
$script:hs2LastResumeHandledUtc = [DateTime]::MinValue
$script:hs2Code10LastSignature = $null
$script:hs2Code10Recovery = 'idle'
$script:hs2Code10DeadlineUtc = [DateTime]::MinValue
$script:wallpaperDisplayLastProbeUtc = [DateTime]::MinValue
$script:wallpaperDisplayBaselineFingerprint = ""
$script:wallpaperDisplayPendingFingerprint = ""
$script:wallpaperDisplayPendingSinceUtc = [DateTime]::MinValue
$script:wallpaperDisplayLastRebindUtc = [DateTime]::MinValue
$script:wallpaperDisplayLastStatus = $null
$script:turzxStackChild = $null
$script:turzxStackStartedUtc = [DateTime]::MinValue
$script:turzxForceRestart = $false
$script:turzxCircuit = $null
$script:turzxBrightnessConsecutiveFailures = 0
$script:turzxSerialRecoveryLastAttemptUtc = [DateTime]::MinValue
$script:startupWindowGuardProcess = $null
$script:startupWindowGuardErrorTask = $null

New-Item -ItemType Directory -Force -Path $outDir | Out-Null
. (Join-Path $scriptDir "SideScreenWatchdogPolicy.ps1")
. $displayPowerPolicy
. $activeRecoveryPolicy
. $windowPreservationPolicy
. $overlayWatchdogPolicy
. (Join-Path $scriptDir 'HS2OwnerAction.ps1')
. (Join-Path $scriptDir 'MetricsEndpointPolicy.ps1')
$script:metricsLastAttemptUtc = [DateTime]::MinValue
$script:metricsRecoveryProcess = $null
$script:metricsNextProbeMs = 0L
$script:metricsHealthUnavailable = $null
$script:metricsLastProcessId = 0
$metricsRecoveryLogPath = Join-Path $outDir 'metrics-recovery.latest.log'

function Write-BoundedLogLine {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Message,
        [Parameter(Mandatory = $true)][int64]$MaxBytes,
        [int]$BackupCount = 3
    )

    try {
        $directory = Split-Path -Parent $Path
        if (-not [string]::IsNullOrWhiteSpace($directory)) {
            New-Item -ItemType Directory -Force -Path $directory | Out-Null
        }

        $recordBytes = [Text.Encoding]::UTF8.GetByteCount($Message + [Environment]::NewLine)
        if ($MaxBytes -gt 0 -and
            (Test-Path -LiteralPath $Path -PathType Leaf) -and
            ((Get-Item -LiteralPath $Path).Length + $recordBytes -gt $MaxBytes)) {
            for ($index = $BackupCount; $index -ge 1; $index--) {
                $source = if ($index -eq 1) { $Path } else { "{0}.{1}" -f $Path, ($index - 1) }
                $destination = "{0}.{1}" -f $Path, $index
                if (Test-Path -LiteralPath $source -PathType Leaf) {
                    Remove-Item -LiteralPath $destination -Force -ErrorAction SilentlyContinue
                    if ((Get-Item -LiteralPath $source).Length -gt $MaxBytes) {
                        Remove-Item -LiteralPath $source -Force
                    }
                    else {
                        Move-Item -LiteralPath $source -Destination $destination -Force
                    }
                }
            }
        }

        Add-Content -LiteralPath $Path -Value $Message -Encoding UTF8
    }
    catch {
        # Diagnostics are best effort: a log viewer must never stop the watchdog.
    }
}

function Write-WatchdogLog {
    param([string]$Message)
    $line = "{0} {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Message
    Write-BoundedLogLine -Path $logPath -Message $line -MaxBytes $MaxWatchdogLogBytes -BackupCount $LogBackupCount
    Write-Host $line
}

function Write-HS2Code10FailClosedWarning {
    param([object]$Readiness)

    $deviceIds = @()
    if ($null -ne $Readiness -and
        $null -ne $Readiness.PSObject.Properties["Code10DeviceInstanceIds"]) {
        $deviceIds = @($Readiness.Code10DeviceInstanceIds | Sort-Object -Unique)
    }
    $signature = if ($deviceIds.Count -gt 0) {
        $deviceIds -join "|"
    }
    else {
        "bound-lian-li-code10"
    }
    if ($signature -cne $script:hs2Code10LastSignature) {
        Write-WatchdogLog (
            "HS2 LIAN LI Code10 fail-closed devices={0}; no automatic PnP, hub restart, device removal, or scan will run." -f `
                $deviceIds.Count)
        $script:hs2Code10LastSignature = $signature
    }
}

function Invoke-HS2Code10ModeRecovery($Readiness, [DateTime]$NowUtc) {
    if ($script:hs2Code10Recovery -cin @('cleared','failed','finished')) { return $false }
    if ($script:hs2Code10Recovery -ceq 'idle') {
        if (-not $Readiness.CanSwitchToNative) { return $false }
        $script:hs2Code10Recovery = 'waiting'
        $script:hs2Code10DeadlineUtc = $NowUtc.AddMinutes(3)
        Write-WatchdogLog 'HS2 bound display Code10; one native-mode recovery window opened (180s)'
    }
    if ($NowUtc -ge $script:hs2Code10DeadlineUtc) { return $false }
    if ($script:hs2Code10Recovery -ceq 'waiting' -and $Readiness.CanSwitchToNative) {
        try {
            $controller = Get-HS2Controller -ServicePort $LConnectServicePort -RequireUnique
            if ($controller.IsSecondaryScreen -and $controller.DevicePath -match 'VID_1A86&PID_AD23') {
                $script:hs2Code10Recovery = 'sent'
                $script:hs2SecondaryLastAttemptUtc = [DateTime]::MinValue
                Write-WatchdogLog 'HS2 bound display Code10; requesting native mode once'
                Invoke-HS2DeviceRequest -DevicePath $controller.DevicePath -Type SetSecondaryScreen `
                    -Body $false -ServicePort $LConnectServicePort | Out-Null
            }
        } catch { Write-WatchdogLog "HS2 Code10 mode request/probe: $($_.Exception.Message); waiting for enumeration" }
    }
    return $true
}

function Resolve-WallpaperEngineControlExecutable {
    $currentSessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
    $controllerCandidates = New-Object "System.Collections.Generic.List[string]"
    foreach ($engineProcess in @(Get-Process -Name "wallpaper64" -ErrorAction SilentlyContinue)) {
        if ($engineProcess.SessionId -ne $currentSessionId) {
            continue
        }
        $enginePath = $null
        try {
            $enginePath = [string]$engineProcess.Path
        }
        catch {
            continue
        }
        if ([string]::IsNullOrWhiteSpace($enginePath)) {
            continue
        }
        $controllerPath = Join-Path (Split-Path -Parent $enginePath) "wallpaper32.exe"
        if (Test-Path -LiteralPath $controllerPath -PathType Leaf) {
            [void]$controllerCandidates.Add($controllerPath)
        }
    }

    $uniqueControllers = @($controllerCandidates | Sort-Object -Unique)
    if ($uniqueControllers.Count -ne 1) {
        return $null
    }
    return [string]$uniqueControllers[0]
}

function Invoke-WallpaperEngineRenderRebind {
    $controlExecutable = Resolve-WallpaperEngineControlExecutable
    if ([string]::IsNullOrWhiteSpace($controlExecutable)) {
        return [pscustomobject]@{
            Dispatched = $false
            Status = "control-client-unavailable"
        }
    }

    $currentSessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
    $userShells = @(
        Get-Process -Name "explorer" -ErrorAction SilentlyContinue |
            Where-Object { $_.SessionId -eq $currentSessionId }
    )
    if ($userShells.Count -eq 0) {
        return [pscustomobject]@{
            Dispatched = $false
            Status = "user-shell-unavailable"
        }
    }

    $shellApplication = $null
    try {
        $shellApplicationType = [Type]::GetTypeFromProgID("Shell.Application")
        if ($null -eq $shellApplicationType) {
            throw "Shell.Application is unavailable."
        }
        $shellApplication = [Activator]::CreateInstance($shellApplicationType)
        if ($null -eq $shellApplication) {
            throw "Shell.Application could not be created."
        }

        # Dispatch through the existing interactive shell, rather than creating
        # an elevated wallpaper worker from this Highest watchdog process.
        $workingDirectory = Split-Path -Parent $controlExecutable
        $shellApplication.ShellExecute(
            $controlExecutable,
            "-control play",
            $workingDirectory,
            "open",
            0)
        return [pscustomobject]@{
            Dispatched = $true
            Status = "control-play-dispatched"
        }
    }
    catch {
        return [pscustomobject]@{
            Dispatched = $false
            Status = "control-dispatch-failed"
            Error = $_.Exception.Message
        }
    }
    finally {
        if ($null -ne $shellApplication) {
            try {
                [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shellApplication)
            }
            catch { }
        }
    }
}

function Invoke-WallpaperEngineDisplayRecovery {
    if (Test-DesktopContinuityWorker) { return }
    $nowUtc = [DateTime]::UtcNow
    if ($script:wallpaperDisplayLastProbeUtc -ne [DateTime]::MinValue -and
        ($nowUtc - $script:wallpaperDisplayLastProbeUtc).TotalSeconds -lt
        $WallpaperDisplayProbeSeconds) {
        return
    }
    $script:wallpaperDisplayLastProbeUtc = $nowUtc

    try {
        $nativeMethods = Initialize-HS2ExclusiveWindowGuardNativeMethods
        if ($null -eq $nativeMethods) {
            throw "display monitor snapshot methods are unavailable."
        }
        $monitors = @($nativeMethods::CaptureMonitors())
        $monitorIdentities = @($nativeMethods::CaptureMonitorIdentities())
        $activeDeviceNames = @(
            $monitors | ForEach-Object { [string]$_.DeviceName } | Sort-Object -Unique
        )
        $mttParticipates = @(
            $monitorIdentities | Where-Object {
                $activeDeviceNames -contains [string]$_.DeviceName -and
                [string]$_.MonitorDeviceId -like 'MONITOR\MTT1337\*'
            }
        ).Count -gt 0
        $mttDevices = @()
        if ($mttParticipates) {
            $mttMonitorNodes = @(
                Get-PnpDevice `
                    -PresentOnly `
                    -InstanceId "DISPLAY\MTT1337\*" `
                    -ErrorAction Stop
            )
            $mttBackingNodes = @(
                Get-PnpDevice `
                    -PresentOnly `
                    -InstanceId "ROOT\DISPLAY\*" `
                    -ErrorAction Stop
            )
            $mttBinding = Get-WallpaperEngineMttBindingDecision `
                -MttMonitorNodes $mttMonitorNodes `
                -BackingNodes $mttBackingNodes `
                -PropertyReader {
                    param($InstanceId, $KeyName)
                    Get-HS2PnpPropertyValue `
                        -InstanceId ([string]$InstanceId) `
                        -KeyName ([string]$KeyName)
                }
            if ($mttBinding.Found) {
                $mttDevices = @($mttBinding.Device)
            }
        }
        $hs2BindingHealthy = $false
        if ($script:hs2DisplayStateActive) {
            $hs2BindingHealthy = Test-HS2CurrentSecondaryBindingHealthy
        }
        $health = Get-WallpaperEngineDisplayHealthDecision `
            -Monitors $monitors `
            -MonitorIdentities $monitorIdentities `
            -MttDevices $mttDevices `
            -Hs2SecondaryActive $script:hs2DisplayStateActive `
            -Hs2BindingHealthy $hs2BindingHealthy
        $currentFingerprint = Get-WallpaperEngineTopologyFingerprint `
            -Monitors $monitors
    }
    catch {
        $status = "probe-failed"
        if ($status -cne $script:wallpaperDisplayLastStatus) {
            Write-WatchdogLog (
                "Wallpaper Engine display recovery action={0}: {1}" -f `
                    $status,
                    $_.Exception.Message)
            $script:wallpaperDisplayLastStatus = $status
        }
        return
    }

    $decision = Get-WallpaperEngineRebindDecision `
        -BaselineFingerprint $script:wallpaperDisplayBaselineFingerprint `
        -PendingFingerprint $script:wallpaperDisplayPendingFingerprint `
        -CurrentFingerprint $currentFingerprint `
        -PendingSinceUtc $script:wallpaperDisplayPendingSinceUtc `
        -LastRebindUtc $script:wallpaperDisplayLastRebindUtc `
        -NowUtc $nowUtc `
        -Healthy $health.Eligible `
        -StabilitySeconds $WallpaperDisplayStabilitySeconds `
        -CooldownSeconds $WallpaperRenderRebindCooldownSeconds
    $script:wallpaperDisplayPendingFingerprint = [string]$decision.PendingFingerprint
    $script:wallpaperDisplayPendingSinceUtc = [DateTime]$decision.PendingSinceUtc

    $rebindStatus = $null
    switch ([string]$decision.Action) {
        "Baseline" {
            $script:wallpaperDisplayBaselineFingerprint = $currentFingerprint
        }
        "Rebind" {
            $rebind = Invoke-WallpaperEngineRenderRebind
            # Fallback is bounded to a real topology event. The normal fast
            # worker handles playback with its own limited retries.
            $script:wallpaperDisplayLastRebindUtc = $nowUtc
            $script:wallpaperDisplayBaselineFingerprint = $currentFingerprint
            $script:wallpaperDisplayPendingFingerprint = ""
            $script:wallpaperDisplayPendingSinceUtc = [DateTime]::MinValue
            $rebindStatus = [string]$rebind.Status
        }
    }

    $status = "{0}|health={1}|rebind={2}" -f `
        $decision.Action,
        $health.Reason,
        $rebindStatus
    if ($status -cne $script:wallpaperDisplayLastStatus) {
        Write-WatchdogLog (
            "Wallpaper Engine display recovery action={0} health={1} stableSeconds={2} cooldownSeconds={3} retryAfterSeconds={4} rebind={5}" -f `
                $decision.Action,
                $health.Reason,
                $WallpaperDisplayStabilitySeconds,
                $WallpaperRenderRebindCooldownSeconds,
                $decision.RetryAfterSeconds,
                $rebindStatus)
        $script:wallpaperDisplayLastStatus = $status
    }
}

function Stop-Stack {
    param([string]$Reason, [switch]$KeepMetrics, [switch]$CheckFrameProgress)
    Write-WatchdogLog ("stop stack reason={0}" -f $Reason)
    $previousStop = Get-Variable -Name turzxStopWorker -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    if ($null -ne $previousStop) {
        if (-not $previousStop.HasExited) { throw "Previous stop worker PID=$($previousStop.Id) still active; restart deferred" }
        $previousStop.Dispose()
        $script:turzxStopWorker = $null
    }
    function Stop-TrackedStack {
        if (-not $KeepMetrics) { Stop-TurzxMetricsRecovery }
        $trackedChild = $script:turzxStackChild
        if ($null -eq $trackedChild -or $trackedChild.HasExited) { return }
        Write-WatchdogLog ("stopping tracked stack child pid={0} reason={1}" -f $trackedChild.Id, $Reason)
        try { $trackedChild.Kill() }
        catch { if (-not $trackedChild.HasExited) { throw } }
        if (-not $trackedChild.WaitForExit(5000)) {
            throw "Tracked stack child PID=$($trackedChild.Id) did not exit; restart deferred"
        }
    }
    $stopArguments = @(
        "-NoProfile",
        "-ExecutionPolicy", "Bypass",
        "-File", $stopScript,
        "-Root", $Root,
        "-Quiet",
        "-ProcessSnapshotTimeoutSeconds", [string]$StopProcessSnapshotTimeoutSeconds
    )
    if ($KeepMetrics) { $stopArguments += "-KeepMetrics" }
    $ready = $permit = $stopProcess = $null
    $timeoutSeconds = $StopStackTimeoutSeconds
    $limitMs = $timeoutSeconds * 1000
    try {
        if ($CheckFrameProgress) {
            $gate = 'Local\TURZX.SideScreen.Stop.' + [Guid]::NewGuid().ToString('N')
            $ready = [Threading.EventWaitHandle]::new($false, 'ManualReset', "$gate.ready")
            $permit = [Threading.EventWaitHandle]::new($false, 'ManualReset', "$gate.permit")
            $stopArguments += @('-RecoveryGate', $gate, '-RecoveryParentId', [string]$PID)
        }
        else { Stop-TrackedStack }
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $stopProcess = Start-HiddenProcess -FilePath "powershell.exe" -ArgumentList $stopArguments
        $script:turzxStopWorker = $stopProcess
        Write-WatchdogLog ("stop worker started pid={0}" -f $stopProcess.Id)
        while ($CheckFrameProgress -and -not $stopProcess.HasExited -and $clock.ElapsedMilliseconds -lt $limitMs) {
            $sliceMs = [int][Math]::Max(0, [Math]::Min(200, $limitMs - $clock.ElapsedMilliseconds))
            if (-not $ready.WaitOne($sliceMs)) { continue }
            # The child has its snapshot and cannot stop anything until we give permission.
            if (Test-TurzxStreamRecovered) {
                Write-WatchdogLog ("stop cancelled reason={0} phase=after-snapshot; stream recovery check passed" -f $Reason)
                return 'Recovered'
            }
            if ($clock.ElapsedMilliseconds -ge $limitMs -or $stopProcess.HasExited) { break }
            Stop-TrackedStack
            if ($clock.ElapsedMilliseconds -lt $limitMs -and -not $stopProcess.HasExited) { [void]$permit.Set() }
            break
        }
        $remainingMs = [int][Math]::Max(0, $limitMs - $clock.ElapsedMilliseconds)
        if (-not $stopProcess.WaitForExit($remainingMs)) {
            Write-WatchdogLog ("StopSideScreenStack strict total timeout reason={0} timeoutSeconds={1}; restart deferred" -f `
                    $Reason, $timeoutSeconds)
            throw "StopSideScreenStack exceeded strict total timeout: $timeoutSeconds seconds"
        }
        if ($stopProcess.ExitCode -ne 0) {
            throw "Stack stop failed exitCode=$($stopProcess.ExitCode); see $outDir\side-screen-stop.log for process and port evidence"
        }
    }
    finally {
        if ($ready) { $ready.Dispose() }
        if ($permit) { $permit.Dispose() }
        if ($stopProcess) {
            if (-not $stopProcess.HasExited) {
                try { $stopProcess.Kill() }
                catch { if (-not $stopProcess.HasExited) { Write-WatchdogLog $_.Exception.Message } }
                if (-not $stopProcess.WaitForExit(5000)) {
                    throw "Stop worker PID=$($stopProcess.Id) did not exit; restart deferred"
                }
            }
            $stopProcess.Dispose()
            $script:turzxStopWorker = $null
        }
    }
}

function Update-TurzxPanelConnection {
    param([switch]$CheckArrival)
    try {
        $endpoint = Get-TurzxNativeSerialEndpoint -Port $script:turzxPinnedPort
    }
    catch {
        if (-not $script:turzxWaitingForPanel) { Write-WatchdogLog "TURZX waiting for panel: $($_.Exception.Message)" }
        $script:turzxWaitingForPanel = $true
        return 'Waiting'
    }
    $reconnected = $script:turzxWaitingForPanel -or ($script:turzxEndpointId -and
        ($script:turzxEndpointId -ine $endpoint.InstanceId -or $script:Port -ine $endpoint.Port))
    if ($CheckArrival -and -not $reconnected -and $script:turzxStackStartedUtc -ne [DateTime]::MinValue) {
        # A quick replug into the same socket can reuse both the instance and COM number.
        $arrival = Get-PnpDeviceProperty -InstanceId $endpoint.InstanceId -KeyName DEVPKEY_Device_LastArrivalDate -ErrorAction SilentlyContinue
        if ($arrival -and $arrival.Data -is [datetime]) {
            $reconnected = $arrival.Data.ToUniversalTime() -gt $script:turzxStackStartedUtc
        }
    }
    if (-not $script:turzxEndpointId -or $reconnected) {
        Write-WatchdogLog "TURZX connected port=$($endpoint.Port) reconnected=$reconnected"
    }
    $script:Port = $endpoint.Port
    $script:turzxEndpointId = $endpoint.InstanceId
    $script:turzxWaitingForPanel = $false
    if ($reconnected) {
        # An old session's terminal fault and endpoint cooldown do not belong to the new device.
        $script:turzxSerialFaultRetryUtc = $null
        $script:turzxSerialFaultConsumed = $true
        $script:turzxSerialRecoveryLastAttemptUtc = [DateTime]::MinValue
        $script:turzxBrightnessConsecutiveFailures = 0
        return 'Reconnected'
    }
    return 'Ready'
}

function Get-TurzxExactSerialEndpoint {
    Get-TurzxVerifiedSerialEndpoint -Port $Port
}

function Wait-TurzxExactSerialEndpointHealthy {
    param(
        [Parameter(Mandatory = $true)][string]$ExpectedInstanceId,
        [ValidateRange(5, 60)][int]$TimeoutSeconds = 20
    )

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    do {
        try {
            $endpoint = Get-TurzxExactSerialEndpoint
            if ([string]$endpoint.InstanceId -ieq $ExpectedInstanceId) {
                return $endpoint
            }
        }
        catch {
            # The exact endpoint may disappear briefly during re-enumeration.
        }
        Start-Sleep -Milliseconds 250
    } while ([DateTime]::UtcNow -lt $deadline)

    return $null
}

function Invoke-TurzxExactSerialEndpointRestart {
    param([string]$InstanceId)

    & (Join-Path $env:WINDIR 'System32\pnputil.exe') /restart-device $InstanceId 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "pnputil restart failed exitCode=$LASTEXITCODE"
    }
}

function Invoke-TurzxSerialEndpointRecovery {
    param([switch]$EndpointFault)

    $nowUtc = [DateTime]::UtcNow
    $decision = Get-TurzxSerialEndpointRecoveryDecision `
        -ConsecutiveBrightnessFailures `
            $script:turzxBrightnessConsecutiveFailures `
        -LastAttemptUtc $script:turzxSerialRecoveryLastAttemptUtc `
        -NowUtc $nowUtc `
        -FailureThreshold $TurzxSerialRecoveryFailureThreshold `
        -RetrySeconds $TurzxSerialRecoveryRetrySeconds `
        -EndpointFault:$EndpointFault
    if ($decision.Action -ne "RestartEndpoint") {
        return [pscustomobject]@{
            Action = [string]$decision.Action
            Recovered = $false
            RetryAfterSeconds = [int]$decision.RetryAfterSeconds
            Reason = if ($decision.Action -eq "Wait") {
                "serial-restart-rate-limited"
            }
            else {
                "serial-failure-threshold-not-reached"
            }
        }
    }

    $streamOwners = @(
        Get-Process "TURZX.SideScreen.Stream*" -ErrorAction SilentlyContinue)
    if ($EndpointFault -and $streamOwners.Count -eq 1) {
        try {
            if ($streamOwners[0].WaitForExit(2000)) {
                $streamOwners = @(Get-Process "TURZX.SideScreen.Stream*" -ErrorAction SilentlyContinue)
            }
        }
        catch { } # Keep the owner and block endpoint recovery if its exit is uncertain.
    }
    if ($streamOwners.Count -ne 0) {
        Write-WatchdogLog (
            "TURZX exact serial recovery refused; active stream owners={0}" -f `
                (@($streamOwners | ForEach-Object Id) -join ","))
        return [pscustomobject]@{
            Action = "Blocked"
            Recovered = $false
            RetryAfterSeconds = 0
            Reason = "active-stream-owner"
        }
    }

    $script:turzxSerialRecoveryLastAttemptUtc = $nowUtc
    try {
        $endpoint = Get-TurzxExactSerialEndpoint
        Invoke-TurzxExactSerialEndpointRestart -InstanceId ([string]$endpoint.InstanceId)

        $ready = Wait-TurzxExactSerialEndpointHealthy `
            -ExpectedInstanceId ([string]$endpoint.InstanceId) `
            -TimeoutSeconds $TurzxSerialRecoveryWaitSeconds
        if ($null -eq $ready) {
            throw "exact endpoint did not return before timeout"
        }

        Write-WatchdogLog (
            "TURZX exact serial endpoint recovered port={0} identity=VID_0525&PID_A4A7" -f `
                [string]$ready.Port)
        return [pscustomobject]@{
            Action = "RestartEndpoint"
            Recovered = $true
            RetryAfterSeconds = 0
            Reason = "exact-endpoint-restarted"
        }
    }
    catch {
        Write-WatchdogLog (
            "TURZX exact serial endpoint recovery failed: {0}" -f `
                $_.Exception.Message)
        return [pscustomobject]@{
            Action = "Failed"
            Recovered = $false
            RetryAfterSeconds = $TurzxSerialRecoveryRetrySeconds
            Reason = $_.Exception.Message
        }
    }
}

function Invoke-TurzxSerialFaultRecovery {
    param([object]$Child)

    if (-not [object]::ReferenceEquals($Child, $script:turzxStackChild)) { return }
    try {
        # Let the stack publish the failure evidence before retiring its exact process.
        if ($null -ne $Child -and -not $Child.WaitForExit(8000)) {
            try { $Child.Kill() }
            catch { if (-not $Child.HasExited) { throw } }
            if (-not $Child.WaitForExit(2000)) { throw 'tracked stack did not exit' }
        }
    }
    catch {
        Write-WatchdogLog ("TURZX serial fault stack exit proof deferred: {0}" -f $_.Exception.Message)
        return
    }

    $recovery = Invoke-TurzxSerialEndpointRecovery -EndpointFault
    Write-WatchdogLog ("TURZX serial fault action={0} reason={1} retrySeconds={2}" -f `
        $recovery.Action, $recovery.Reason, $recovery.RetryAfterSeconds)
    if ($recovery.Action -eq "Wait") {
        $script:turzxSerialFaultRetryUtc = [DateTime]::UtcNow.AddSeconds($recovery.RetryAfterSeconds)
    }
    if ($recovery.Recovered) {
        return Invoke-TurzxStackRestartAttempt -Reason "serial-endpoint-unresponsive" -StreamOnly
    }
}

function Invoke-TurzxFailureCircuitBreaker {
    param([Parameter(Mandatory = $true)][string]$Reason)

    if (Test-TurzxStreamRecovered) { return }
    $stopProven = $false
    Set-Content -LiteralPath $pausedPath -Value (Get-Date -Format "o") -Encoding ASCII
    Write-WatchdogLog ("failure circuit open reason={0} cooldownSeconds={1}" -f $Reason, $FailureCircuitBreakerSeconds)
    try {
        try {
            if ((Stop-Stack -Reason ("failure-circuit/{0}" -f $Reason) -KeepMetrics -CheckFrameProgress) -eq 'Recovered') { return }
            $stopProven = $true
        }
        catch {
            Write-WatchdogLog ("failure circuit stop proof deferred reason={0} type={1} error={2}" -f `
                $Reason, $_.Exception.GetType().FullName, $_.Exception.Message)
        }
        $serialRecovery = if ($stopProven) { Invoke-TurzxSerialEndpointRecovery } else {
            [pscustomobject]@{ Action = 'Deferred'; Recovered = $false; Reason = 'stack stop unproved' }
        }
        $cooldownSeconds = if ([bool]$serialRecovery.Recovered) {
            2
        }
        else {
            $FailureCircuitBreakerSeconds
        }
        Write-WatchdogLog (
            "failure circuit serial recovery action={0} recovered={1} reason={2} cooldownSeconds={3}" -f `
                [string]$serialRecovery.Action,
                [bool]$serialRecovery.Recovered,
                [string]$serialRecovery.Reason,
                $cooldownSeconds)
        # Return to the normal power, repair and connection poll while the retry is pending.
        $script:turzxCircuit = @{
            Deadline = (Get-TurzxMonotonicMilliseconds) + 1000L * $cooldownSeconds
            Reason = $Reason
            StopProven = $stopProven
        }
    }
    finally {
        if (-not $script:turzxCircuit) {
            Remove-Item -LiteralPath $pausedPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Set-TurzxPanelBrightness {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateRange(0, 255)]
        [int]$Brightness
    )

    try {
        $output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $brightnessScript `
            -Root $Root `
            -Port $Port `
            -Brightness $Brightness 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw ($output -join " ")
        }
        $script:turzxBrightnessConsecutiveFailures = 0
        Write-WatchdogLog ("TURZX brightness applied brightness={0}" -f $Brightness)
        return $true
    }
    catch {
        $script:turzxBrightnessConsecutiveFailures++
        Write-WatchdogLog ("TURZX brightness failed brightness={0}: {1}" -f $Brightness, $_.Exception.Message)
        return $false
    }
}

function Set-HS2NativeStateFromResult {
    param(
        [Parameter(Mandatory = $true)]$Result,
        [Parameter(Mandatory = $true)][string]$Reason,
        [switch]$ResetStabilityWindow,
        [switch]$PreservePromotionBackoff
    )

    if ($null -eq $Result -or -not [bool]$Result.Verified -or
        [int64]$Result.ControllerType -ne 17104896) {
        throw "HS2 native Active did not return verified controller type 17104896."
    }

    $nowUtc = [DateTime]::UtcNow
    $wasNative = $script:hs2NativeDisplayStateActive
    $modeChanged = [int64]$Result.InitialControllerType -ne 17104896
    $script:hs2NativeDisplayStateActive = $true
    if ($script:hs2Code10Recovery -cin @('waiting','sent')) { $script:hs2Code10Recovery = 'cleared' }
    $script:hs2DisplayStateActive = $false
    if ($ResetStabilityWindow -or -not $wasNative -or $modeChanged -or
        $script:hs2NativeStableSinceUtc -eq [DateTime]::MinValue) {
        $script:hs2NativeStableSinceUtc = $nowUtc
        $script:hs2SecondaryStabilityWaitLogged = $false
        if (-not $PreservePromotionBackoff) {
            $script:hs2SecondaryLastAttemptUtc = [DateTime]::MinValue
            $script:hs2SecondaryPromotionFailures = 0
            $script:hs2SecondaryHoldLogged = $false
        }
    }
    $script:hs2ActiveLastVerifiedUtc = $nowUtc
    $script:hs2ActiveConsecutiveFailures = 0
    $script:hs2ActiveCurrentRetrySeconds = $HS2ActiveRetrySeconds
    $script:hs2OverlayRebindRequired = $true
    return $Result
}

function Get-HS2CurrentSecondaryDesktopPathDecision {
    $nativeMethods = Initialize-HS2ExclusiveWindowGuardNativeMethods
    if ($null -eq $nativeMethods) {
        return [pscustomobject]@{
            Active = $false
            Reason = "desktop-monitor-snapshot-unavailable"
            TargetMonitorDevice = $null
        }
    }

    try {
        return Get-HS2SecondaryDesktopTopologyDecision `
            -Monitors @($nativeMethods::CaptureMonitors()) `
            -MonitorIdentities @($nativeMethods::CaptureMonitorIdentities())
    }
    catch {
        return [pscustomobject]@{
            Active = $false
            Reason = "desktop-monitor-snapshot-failed"
            TargetMonitorDevice = $null
        }
    }
}

function Wait-HS2SecondaryDesktopPathActive {
    param(
        [ValidateRange(2, 30)][int]$TimeoutSeconds = 10,
        [ValidateRange(1, 5)][int]$PollSeconds = 2,
        [ValidateRange(2, 3)][int]$RequiredConsecutiveSamples = 2
    )

    $deadlineUtc = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $consecutiveSamples = 0
    while ($true) {
        $lastDecision = Get-HS2CurrentSecondaryDesktopPathDecision
        if ([bool]$lastDecision.Active) {
            $consecutiveSamples++
            if ($consecutiveSamples -ge $RequiredConsecutiveSamples) {
                return $lastDecision
            }
        }
        else {
            $consecutiveSamples = 0
        }
        # Read once after the last wait. A first sighting at timeout is not confirmation.
        if ([DateTime]::UtcNow -ge $deadlineUtc) {
            if (-not $lastDecision.Active) { return $lastDecision }
            return [pscustomobject]@{
                Active = $false
                Reason = "hs2-desktop-path-not-stable"
                TargetMonitorDevice = $null
            }
        }
        Start-Sleep -Seconds $PollSeconds
    }
}

function Set-HS2VerifiedSecondaryState {
    param(
        [Parameter(Mandatory = $true)]$Result,
        [Parameter(Mandatory = $true)][string]$Reason,
        [switch]$PreservedAtStartup
    )

    if ($null -eq $Result -or -not [bool]$Result.Verified -or
        [int64]$Result.ControllerType -ne 17104897) {
        throw "HS2 secondary Active did not return verified controller type 17104897."
    }
    if (-not (Wait-HS2UsbDisplayHealthy -TimeoutSeconds 15)) {
        throw "HS2 secondary controller returned, but the bound AD23/LED topology did not become physically healthy."
    }
    if (-not (Save-HS2UsbTopologyBinding -Path $hs2UsbTopologyBindingPath)) {
        throw "HS2 secondary topology binding was not uniquely verified."
    }
    $desktopPath = Wait-HS2SecondaryDesktopPathActive
    if (-not [bool]$desktopPath.Active) {
        throw "HS2 secondary USB binding is healthy, but its Windows desktop path is inactive: $($desktopPath.Reason)."
    }

    $nowUtc = [DateTime]::UtcNow
    $script:hs2NativeDisplayStateActive = $false
    $script:hs2DisplayStateActive = $true
    if ($script:hs2Code10Recovery -cin @('waiting','sent')) { $script:hs2Code10Recovery = 'cleared' }
    $script:hs2ActiveLastVerifiedUtc = $nowUtc
    $script:hs2ActiveConsecutiveFailures = 0
    $script:hs2SecondaryPromotionFailures = 0
    $script:hs2ActiveCurrentRetrySeconds = $HS2ActiveRetrySeconds
    $script:hs2OverlayRebindRequired = $true
    if ($PreservedAtStartup -and
        $script:hs2SecondaryLastAttemptUtc -eq [DateTime]::MinValue) {
        # Treat the already-present secondary mode as this epoch's one allowed
        # topology state.  If it later fails, the epoch cannot oscillate.
        $script:hs2SecondaryLastAttemptUtc = $nowUtc
    }
    Enable-DesktopWindowPreservation
    if ($PreservedAtStartup) {
        Write-WatchdogLog (
            "HS2 secondary preserve verified reason={0}; AD23 binding saved and overlay may activate" -f `
                $Reason)
    }
    else {
        Write-WatchdogLog (
            "HS2 secondary promotion verified reason={0}; AD23 binding saved and overlay may activate" -f `
                $Reason)
    }
    return $Result
}

function Set-HS2PreservedActiveState {
    param(
        [Parameter(Mandatory = $true)][string]$Reason,
        [switch]$ResetStabilityWindow,
        [switch]$PreservePromotionBackoff
    )

    # With no mode override, this call may repair screen-on/offline-clock state
    # but cannot issue SetSecondaryScreen.  Preserve AD23 when firmware/boot
    # already provided it; only an actual 17104896 controller enters the
    # stabilization-and-promotion path.
    $result = Invoke-HS2PowerState -State Active -ServicePort $LConnectServicePort
    switch ([int64]$result.ControllerType) {
        17104897 {
            return Set-HS2VerifiedSecondaryState `
                -Result $result `
                -Reason $Reason `
                -PreservedAtStartup
        }
        17104896 {
            return Set-HS2NativeStateFromResult `
                -Result $result `
                -Reason $Reason `
                -ResetStabilityWindow:$ResetStabilityWindow `
                -PreservePromotionBackoff:$PreservePromotionBackoff
        }
        default {
            throw "L-Connect returned unsupported HS2 controller type $($result.ControllerType)."
        }
    }
}

function Test-HS2CurrentSecondaryUsbBindingHealthy {
    $expected = Read-HS2UsbTopologyBinding -Path $hs2UsbTopologyBindingPath
    $current = Get-HS2HealthyUsbTopologyBinding
    if ($null -eq $expected -or $null -eq $current) {
        return $false
    }

    $usbBindingHealthy = (
        [int]$expected.SchemaVersion -eq 2 -and
        [int]$current.SchemaVersion -eq 2 -and
        [string]$current.HubInstanceId -ieq [string]$expected.HubInstanceId -and
        [string]$current.DisplayInstanceId -ieq [string]$expected.DisplayInstanceId -and
        [string]$current.DisplayInterfaceInstanceId -ieq
            [string]$expected.DisplayInterfaceInstanceId -and
        [string]$current.LedInstanceId -ieq [string]$expected.LedInstanceId)
    if (-not $usbBindingHealthy) {
        return $false
    }

    return $true
}

function Test-HS2CurrentSecondaryBindingHealthy {
    if (-not (Test-HS2CurrentSecondaryUsbBindingHealthy)) {
        return $false
    }

    return [bool](Get-HS2CurrentSecondaryDesktopPathDecision).Active
}

function Invoke-HS2SecondaryActiveMaintenance {
    $nowUtc = [DateTime]::UtcNow
    $decision = Get-HS2ActiveRecoveryDecision `
        -DesiredActive $script:hs2DisplayStateDesiredActive `
        -VerifiedActive $script:hs2DisplayStateActive `
        -LastAttemptUtc $script:hs2ActiveLastAttemptUtc `
        -LastVerifiedUtc $script:hs2ActiveLastVerifiedUtc `
        -NowUtc $nowUtc `
        -RetrySeconds $HS2ActiveRetrySeconds `
        -VerifySeconds $HS2ActiveVerifySeconds
    if ($decision.Action -ne "Verify") {
        return
    }

    $script:hs2ActiveLastAttemptUtc = $nowUtc
    try {
        # Preserve is non-topology-mutating: it may repair screen-on state on
        # the existing controller, but it cannot call SetSecondaryScreen.
        $result = Invoke-HS2PowerState -State Active -ServicePort $LConnectServicePort
        if ([int64]$result.ControllerType -eq 17104896) {
            if ($script:hs2SecondaryLastAttemptUtc -eq [DateTime]::MinValue) {
                $script:hs2SecondaryLastAttemptUtc = $nowUtc
            }
            Set-HS2NativeStateFromResult `
                -Result $result `
                -Reason "secondary-health-returned-native" `
                -ResetStabilityWindow `
                -PreservePromotionBackoff | Out-Null
            Write-WatchdogLog "HS2 secondary health returned native controller; holding native mode for this epoch"
            return
        }
        if ([int64]$result.ControllerType -ne 17104897) {
            throw "HS2 secondary controller is no longer in Windows-secondary mode."
        }
        if (-not (Test-HS2CurrentSecondaryUsbBindingHealthy)) {
            throw "HS2 exact AD23/MI00/LED USB binding is no longer healthy."
        }
        $desktopPath = Get-HS2CurrentSecondaryDesktopPathDecision
        if (-not [bool]$desktopPath.Active) {
            throw "HS2 Windows desktop path is inactive: $($desktopPath.Reason)."
        }

        $script:hs2ActiveLastVerifiedUtc = [DateTime]::UtcNow
        $script:hs2ActiveConsecutiveFailures = 0
        $script:hs2ActiveCurrentRetrySeconds = $HS2ActiveRetrySeconds
    }
    catch {
        # Do not attempt a mode transition while a controller/bus is failing.
        # Fail closed, stop the overlay in the same loop, and wait for natural
        # controller discovery.  The epoch marker prevents later oscillation.
        if ($script:hs2SecondaryLastAttemptUtc -eq [DateTime]::MinValue) {
            $script:hs2SecondaryLastAttemptUtc = $nowUtc
        }
        $script:hs2DisplayStateActive = $false
        $script:hs2NativeDisplayStateActive = $false
        $script:hs2OverlayRebindRequired = $true
        $script:hs2ActiveConsecutiveFailures++
        $script:hs2ActiveCurrentRetrySeconds = $HS2ActiveSlowRetrySeconds
        Write-WatchdogLog (
            "HS2 secondary health lost; preserving topology and waiting for controller recovery: {0}" -f `
                $_.Exception.Message)
    }
}

function Invoke-HS2InitialActiveMaintenance {
    param([string]$Reason = "watchdog-loop")

    if (-not $script:hs2DisplayStateDesiredActive) {
        return
    }

    $nowUtc = [DateTime]::UtcNow
    $retrySeconds = $script:hs2ActiveCurrentRetrySeconds
    if ($script:hs2NativeLastAttemptUtc -ne [DateTime]::MinValue -and
        ($nowUtc - $script:hs2NativeLastAttemptUtc).TotalSeconds -lt $retrySeconds) {
        return
    }

    $wasNative = $script:hs2NativeDisplayStateActive
    $preservePromotionAttempt =
        $script:hs2SecondaryLastAttemptUtc -ne [DateTime]::MinValue
    $script:hs2NativeLastAttemptUtc = $nowUtc

    $controllerReadiness = $null
    try {
        $controllerReadiness = Get-HS2ControllerReadiness `
            -BindingPath $hs2UsbTopologyBindingPath
    }
    catch {
        $controllerReadiness = [pscustomobject]@{
            Action = "Wait"
            Reason = "controller-readiness-probe-failed"
            EndpointInstanceId = $null
        }
    }
    if ($controllerReadiness.Action -ne "Ready") {
        if ([string]$controllerReadiness.Reason -ceq
            "bound-lian-li-code10-fail-closed") {
            if (Invoke-HS2Code10ModeRecovery $controllerReadiness $nowUtc) { return }
            $script:hs2Code10Recovery = 'failed'
            Write-HS2Code10FailClosedWarning -Readiness $controllerReadiness
        }
        else {
            $script:hs2Code10LastSignature = $null
            if ([string]$controllerReadiness.Reason -ceq 'bound-controller-in-bootloader-mode' -and
                $script:hs2Code10Recovery -cin @('idle','finished')) {
                Publish-HS2OwnerActionState $hs2OwnerActionStatePath 'boot-rom'
            }
        }
        $script:hs2NativeDisplayStateActive = $false
        $script:hs2DisplayStateActive = $false
        $script:hs2ActiveCurrentRetrySeconds = $HS2ActiveRetrySeconds
        if ([string]$script:hs2ControllerReadinessWaitReason -cne
            [string]$controllerReadiness.Reason) {
            Write-WatchdogLog (
                "HS2 controller readiness wait reason={0} endpoint={1}; no L-Connect mode command or USB/PnP recovery will run" -f `
                    $controllerReadiness.Reason,
                    $controllerReadiness.EndpointInstanceId)
            $script:hs2ControllerReadinessWaitReason = [string]$controllerReadiness.Reason
        }
        return
    }
    $script:hs2Code10LastSignature = $null
    if ($null -ne $script:hs2ControllerReadinessWaitReason) {
        Write-WatchdogLog (
            "HS2 controller endpoint ready endpoint={0}; resuming preserved-mode L-Connect activation" -f `
                $controllerReadiness.EndpointInstanceId)
        $script:hs2ControllerReadinessWaitReason = $null
    }

    if ([string]$controllerReadiness.EndpointInstanceId -match
        '(?i)VID_1A86&PID_AD23') {
        $desktopPath = Get-HS2CurrentSecondaryDesktopPathDecision
        if (-not [bool]$desktopPath.Active) {
            $script:hs2NativeDisplayStateActive = $false
            $script:hs2DisplayStateActive = $false
            $script:hs2ActiveCurrentRetrySeconds = $HS2ActiveSlowRetrySeconds
            if ([string]$script:hs2DesktopPathWaitReason -cne
                [string]$desktopPath.Reason) {
                Write-WatchdogLog (
                    "HS2 secondary controller is present but Windows desktop path is inactive reason={0}; overlay stopped and no L-Connect mode command will run" -f `
                        $desktopPath.Reason)
                $script:hs2DesktopPathWaitReason = [string]$desktopPath.Reason
            }
            return
        }
        $script:hs2DesktopPathWaitReason = $null
    }

    try {
        $result = Set-HS2PreservedActiveState `
            -Reason $Reason `
            -ResetStabilityWindow:(-not $wasNative) `
            -PreservePromotionBackoff:$preservePromotionAttempt
        if ([int64]$result.ControllerType -eq 17104896 -and -not $wasNative) {
            Write-WatchdogLog (
                "HS2 native controller ready reason={0} controllerType=17104896; secondary promotion waits {1}s" -f `
                    $Reason,
                    $HS2SecondaryPromotionGraceSeconds)
        }
    }
    catch {
        $script:hs2NativeDisplayStateActive = $false
        $script:hs2DisplayStateActive = $false
        $script:hs2ActiveConsecutiveFailures++
        $script:hs2ActiveCurrentRetrySeconds = if (
            $script:hs2ActiveConsecutiveFailures -ge 3) {
            $HS2ActiveSlowRetrySeconds
        }
        else {
            $HS2ActiveRetrySeconds
        }
        Write-WatchdogLog (
            "HS2 initial active recovery failed reason={0} count={1} retrySeconds={2}: {3}" -f `
                $Reason,
                $script:hs2ActiveConsecutiveFailures,
                $script:hs2ActiveCurrentRetrySeconds,
                $_.Exception.Message)
        Invoke-HS2NativeLConnectServiceRecovery
    }
}

function Invoke-HS2NativeLConnectServiceRecovery {
    # L-Connect restart is intentionally narrower than a USB/PnP recovery:
    # it is permitted once only when the previously bound dedicated hub has a
    # physically healthy native A068 or Secondary AD23 endpoint but the
    # controller API cannot answer.  It never clears the secondary-promotion
    # marker, so it cannot cause topology oscillation.
    if ($script:hs2LConnectRecoveryAttempted) {
        return
    }

    $nowUtc = [DateTime]::UtcNow
    $startupDecision = Get-HS2RecoveryEscalationDecision `
        -WatchdogStartedUtc $watchdogStartedUtc `
        -NowUtc $nowUtc `
        -GraceSeconds $HS2LConnectRecoveryStartupGraceSeconds
    if ($startupDecision.Action -eq "Wait") {
        if (-not $script:hs2LConnectRecoveryGraceLogged) {
            Write-WatchdogLog (
                "HS2 L-Connect recovery deferred for startup stabilization remainingSeconds={0:N0}" -f `
                    $startupDecision.RetryAfterSeconds)
            $script:hs2LConnectRecoveryGraceLogged = $true
        }
        return
    }

    $eligibility = $null
    try {
        $eligibility = Get-HS2LConnectServiceRecoveryEligibility `
            -BindingPath $hs2UsbTopologyBindingPath
    }
    catch {
        Write-WatchdogLog (
            "HS2 L-Connect recovery eligibility probe failed safely: {0}" -f `
                $_.Exception.Message)
        return
    }
    $decision = Get-HS2LConnectRecoveryFollowUpDecision `
        -DisplayHealthy ([bool]$eligibility.Eligible) `
        -RecoveryAttempted $script:hs2LConnectRecoveryAttempted `
        -RecoveryStartedUtc $script:hs2LConnectRecoveryStartedUtc `
        -NowUtc $nowUtc `
        -GraceSeconds $HS2LConnectRecoveryGraceSeconds
    if ($decision.Action -ne "RestartService") {
        if ($decision.Action -eq "SlowRetry" -and -not $eligibility.Eligible) {
            Write-WatchdogLog (
                "HS2 L-Connect recovery skipped reason={0}; secondaryAttemptPreserved={1}" -f `
                    $eligibility.Reason,
                    ($script:hs2SecondaryLastAttemptUtc -ne [DateTime]::MinValue))
        }
        return
    }

    $script:hs2LConnectRecoveryAttempted = $true
    $script:hs2LConnectRecoveryStartedUtc = $nowUtc
    $serviceRecovery = Invoke-HS2LConnectServiceRecovery `
        -BindingPath $hs2UsbTopologyBindingPath `
        -ServicePort $LConnectServicePort
    Write-WatchdogLog (
        "HS2 L-Connect recovery attempted={0} recovered={1} reason={2} endpoint={3}; secondaryAttemptPreserved={4}" -f `
            $serviceRecovery.Attempted,
            $serviceRecovery.Recovered,
            $serviceRecovery.Reason,
            $eligibility.EndpointInstanceId,
            ($script:hs2SecondaryLastAttemptUtc -ne [DateTime]::MinValue))
    if ($serviceRecovery.Recovered) {
        $script:hs2ActiveCurrentRetrySeconds = $HS2LConnectRecoveryRetrySeconds
        $script:hs2NativeLastAttemptUtc = [DateTime]::MinValue
    }
    else {
        $script:hs2ActiveCurrentRetrySeconds = $HS2ActiveSlowRetrySeconds
    }
}

function Invoke-HS2SecondaryPromotion {
    param([string]$Reason = "watchdog-loop")

    if (-not $script:hs2DisplayStateDesiredActive -or
        $script:hs2DisplayStateActive) {
        return
    }

    $nowUtc = [DateTime]::UtcNow
    $decision = Get-HS2SecondaryPromotionDecision `
        -NativeActive $script:hs2NativeDisplayStateActive `
        -SecondaryVerified $script:hs2DisplayStateActive `
        -NativeStableSinceUtc $script:hs2NativeStableSinceUtc `
        -LastPromotionAttemptUtc $script:hs2SecondaryLastAttemptUtc `
        -NowUtc $nowUtc `
        -StabilitySeconds $HS2SecondaryPromotionGraceSeconds
    if ($decision.Action -eq "WaitNativeStability") {
        if (-not $script:hs2SecondaryStabilityWaitLogged) {
            Write-WatchdogLog (
                "HS2 secondary promotion deferred while native display settles remainingSeconds={0:N0}" -f `
                    $decision.RetryAfterSeconds)
            $script:hs2SecondaryStabilityWaitLogged = $true
        }
        return
    }
    if ($decision.Action -eq "HoldNative") {
        if (-not $script:hs2SecondaryHoldLogged) {
            Write-WatchdogLog "HS2 secondary promotion already attempted; holding native display until the next startup or resume epoch"
            $script:hs2SecondaryHoldLogged = $true
        }
        return
    }
    if ($decision.Action -ne "PromoteSecondary") {
        return
    }

    $script:hs2SecondaryLastAttemptUtc = $nowUtc
    try {
        $result = Invoke-HS2PowerState `
            -State Active `
            -EnableSecondaryScreen `
            -ServicePort $LConnectServicePort
        if ($null -eq $result -or -not [bool]$result.Verified -or
            [int64]$result.ControllerType -ne 17104897) {
            throw "L-Connect did not return verified HS2 secondary controller type 17104897."
        }
        Set-HS2VerifiedSecondaryState `
            -Result $result `
            -Reason $Reason | Out-Null
    }
    catch {
        $script:hs2DisplayStateActive = $false
        $script:hs2NativeDisplayStateActive = $false
        $script:hs2OverlayRebindRequired = $true
        $script:hs2SecondaryPromotionFailures++
        Write-WatchdogLog (
            "HS2 secondary promotion failed reason={0} count={1}; preserving the requested secondary mode and waiting for Windows desktop topology recovery: {2}" -f `
                $Reason,
                $script:hs2SecondaryPromotionFailures,
                $_.Exception.Message)
    }
}

function Invoke-HS2ActiveMaintenance {
    param([string]$Reason = "watchdog-loop")

    if (-not $script:hs2DisplayStateDesiredActive) {
        return
    }
    if ($script:hs2Code10Recovery -cin @('waiting','sent','cleared') -and
        [DateTime]::UtcNow -ge $script:hs2Code10DeadlineUtc) {
        $script:hs2Code10Recovery = 'failed'
        Write-WatchdogLog 'HS2 Code10 mode recovery window expired'
    }
    if ($script:hs2DisplayStateActive) {
        Invoke-HS2SecondaryActiveMaintenance
    }
    elseif (-not $script:hs2NativeDisplayStateActive) {
        Invoke-HS2InitialActiveMaintenance -Reason $Reason
    }
    else { Invoke-HS2SecondaryPromotion -Reason $Reason }
    if ($script:hs2NativeDisplayStateActive) { Publish-HS2OwnerActionState $hs2OwnerActionStatePath 'native-recovered' }
    elseif ($script:hs2Code10Recovery -ceq 'failed') { Publish-HS2OwnerActionState $hs2OwnerActionStatePath 'code10' }
}

function Set-ActiveDisplayState {
    param([string]$Reason)

    $script:hs2DisplayStateDesiredActive = $true
    $script:hs2Code10Recovery = 'idle'
    $script:hs2Code10DeadlineUtc = [DateTime]::MinValue
    $script:hs2DisplayStateActive = $false
    $script:hs2NativeDisplayStateActive = $false
    $script:hs2NativeStableSinceUtc = [DateTime]::MinValue
    $script:hs2NativeLastAttemptUtc = [DateTime]::MinValue
    $script:hs2SecondaryLastAttemptUtc = [DateTime]::MinValue
    $script:hs2SecondaryPromotionFailures = 0
    $script:hs2SecondaryStabilityWaitLogged = $false
    $script:hs2SecondaryHoldLogged = $false
    $script:hs2LConnectRecoveryAttempted = $false
    $script:hs2LConnectRecoveryStartedUtc = [DateTime]::MinValue
    $script:hs2LConnectRecoveryGraceLogged = $false
    $script:hs2ControllerReadinessWaitReason = $null
    $script:hs2ActiveLastAttemptUtc = [DateTime]::MinValue
    $script:hs2ActiveLastVerifiedUtc = [DateTime]::MinValue
    $script:hs2ActiveConsecutiveFailures = 0
    $script:hs2ActiveCurrentRetrySeconds = $HS2ActiveRetrySeconds
    $script:hs2OverlayRebindRequired = $true
    Invoke-HS2ActiveMaintenance -Reason $Reason
}

function Enable-DesktopWindowPreservation {
    if ($NoWindowPreservationPolicy) {
        Write-WatchdogLog "Windows display window preservation disabled by parameter"
        return
    }

    try {
        $result = Enable-WindowsDisplayWindowPreservation
        $changed = if ($result.ChangedSettings.Count -eq 0) {
            "none"
        }
        else {
            $result.ChangedSettings -join ","
        }
        Write-WatchdogLog (
            "Windows display window preservation compliant={0} changed={1} broadcast={2}" -f `
                $result.Compliant,
                $changed,
                $result.Broadcasted)
    }
    catch {
        Write-WatchdogLog (
            "Windows display window preservation failed: {0}" -f $_.Exception.Message)
    }
}

function Invoke-HS2OverlayHealthCheck {
    if (-not $script:hs2DisplayStateActive) {
        if ($script:hs2OverlayRebindRequired) {
            $staleOverlayProcess = Get-HS2OverlayProcess
            if ($null -ne $staleOverlayProcess) {
                $recycle = Stop-HS2OverlayForRebind `
                    -Process $staleOverlayProcess
                Write-WatchdogLog (
                    "HS2 overlay inactive-display cleanup attempted={0} stopped={1} pid={2} reason={3}" -f `
                        $recycle.Attempted,
                        $recycle.Stopped,
                        $recycle.ProcessId,
                        $recycle.Reason)
                if ($recycle.Stopped) {
                    $script:hs2OverlayWasRunning = $false
                    $script:hs2OverlayLastAttemptUtc = [DateTime]::MinValue
                    $script:hs2OverlayRebindRequired = $false
                }
            }
        }
        return
    }

    $nowUtc = [DateTime]::UtcNow
    $overlayProcess = Get-HS2OverlayProcess
    $rebindDecision = Get-HS2OverlayRebindDecision `
        -RebindRequired $script:hs2OverlayRebindRequired `
        -IsRunning ($null -ne $overlayProcess)
    if ($rebindDecision.Action -eq "Recycle") {
        $recycle = Stop-HS2OverlayForRebind -Process $overlayProcess
        Write-WatchdogLog (
            "HS2 overlay display rebind attempted={0} stopped={1} pid={2} reason={3}" -f `
                $recycle.Attempted,
                $recycle.Stopped,
                $recycle.ProcessId,
                $recycle.Reason)
        if (-not $recycle.Stopped) {
            return
        }
        $overlayProcess = $null
        $script:hs2OverlayWasRunning = $false
        $script:hs2OverlayLastAttemptUtc = [DateTime]::MinValue
        $script:hs2OverlayRebindRequired = $false
    }
    elseif ($rebindDecision.Action -eq "Activate") {
        $script:hs2OverlayWasRunning = $false
        $script:hs2OverlayLastAttemptUtc = [DateTime]::MinValue
        $script:hs2OverlayRebindRequired = $false
    }
    $decision = Get-HS2OverlayWatchdogDecision `
        -IsRunning ($null -ne $overlayProcess) `
        -LastAttemptUtc $script:hs2OverlayLastAttemptUtc `
        -NowUtc $nowUtc `
        -RetrySeconds $HS2OverlayRetrySeconds

    if ($decision.Action -eq "Healthy") {
        if ($script:hs2Code10Recovery -cnotin @('idle','finished') -and
            (Test-HS2OverlayRefreshed $hs2OverlaySnapshotPath ([DateTimeOffset]$overlayProcess.StartTime) ([DateTimeOffset]::UtcNow))) {
            $script:hs2Code10Recovery = 'finished'
        }
        Publish-HS2OwnerActionState $hs2OwnerActionStatePath 'recovered' $hs2OverlaySnapshotPath $overlayProcess
        if (-not $script:hs2OverlayWasRunning) {
            Write-WatchdogLog (
                "HS2 overlay healthy pid={0} session={1}" -f `
                    $overlayProcess.Id,
                    $overlayProcess.SessionId)
        }
        $script:hs2OverlayWasRunning = $true
        return
    }

    if ($script:hs2OverlayWasRunning) {
        Write-WatchdogLog "HS2 overlay process disappeared; recovery scheduled"
        $script:hs2OverlayWasRunning = $false
    }
    if ($decision.Action -ne "Activate") {
        return
    }

    $script:hs2OverlayLastAttemptUtc = $nowUtc
    try {
        $activation = Start-HS2OverlayActivation
        Write-WatchdogLog (
            "HS2 overlay activation status={0}" -f $activation.Status)
    }
    catch {
        Write-WatchdogLog (
            "HS2 overlay activation failed: {0}" -f $_.Exception.Message)
    }
}

function Invoke-HS2ExclusiveWindowProtection {
    if ($NoWindowPreservationPolicy) {
        return
    }

    $overlayProcess = Get-HS2OverlayProcess
    [int[]]$overlayProcessIds = @(
        if ($null -ne $overlayProcess) {
            [int]$overlayProcess.Id
        }
    )

    try {
        $guardArguments = @{
            DryRun = (Test-DesktopContinuityWorker)
        }
        if ($overlayProcessIds.Count -gt 0) {
            $guardArguments.OverlayProcessIds = $overlayProcessIds
        }
        $result = Invoke-HS2ExclusiveWindowGuard @guardArguments
        if ([string]$result.OverlayPlacementStatus -ceq "drifted") {
            # Let the existing display-rebind path recreate every overlay
            # window from the verified HS2 geometry on the next watchdog
            # cycle.  Moving only the currently visible HWND would leave
            # hidden card windows with stale coordinates.
            $script:hs2OverlayRebindRequired = $true
        }

        $status = "{0}|target={1}|safe={2}|overlay={3}|visible={4}" -f `
            [string]$result.Status,
            [string]$result.TargetMonitorDevice,
            [string]$result.SafeMonitorDevice,
            [string]$result.OverlayPlacementStatus,
            [int]$result.OverlayVisibleWindowCount
        if ($status -cne $script:hs2WindowGuardLastStatus) {
            Write-WatchdogLog ("HS2 exclusive-window guard {0}" -f $status)
            $script:hs2WindowGuardLastStatus = $status
        }

        $applied = @($result.AppliedActions)
        if ($applied.Count -gt 0) {
            $moved = @($applied | Where-Object { $_.Action -ceq "Move" }).Count
            $minimized = @(
                $applied |
                    Where-Object { $_.Action -ceq "Minimize" }
            ).Count
            $details = @($applied | ForEach-Object {
                '{0} hwnd={1} target=({2},{3},{4},{5})' -f $_.ProcessName, $_.Hwnd, $_.Left, $_.Top, $_.Right, $_.Bottom
            }) -join '; '
            Write-WatchdogLog ("HS2 exclusive-window guard corrected moved={0} minimized={1} windows={2}" -f $moved, $minimized, $details)
        }
        foreach ($action in @($result.BackoffEvents)) {
            Write-WatchdogLog ('HS2 exclusive-window guard backoff process={0} hwnd={1} bounds=({2},{3},{4},{5}) seconds=300' -f
                $action.ProcessName, $action.Hwnd, $action.Left, $action.Top, $action.Right, $action.Bottom)
        }

        $failures = @($result.FailedActions)
        $failureSignature = if ($failures.Count -eq 0) {
            $null
        }
        else {
            @(
                $failures |
                    ForEach-Object {
                        "{0}:{1}:{2}" -f `
                            $_.Action,
                            $_.ProcessId,
                            $_.Hwnd
                    }
            ) -join ","
        }
        if ($failureSignature -cne $script:hs2WindowGuardLastFailure) {
            if ($null -ne $failureSignature) {
                Write-WatchdogLog (
                    "HS2 exclusive-window guard correction failed actions={0}" -f `
                        $failureSignature)
            }
            $script:hs2WindowGuardLastFailure = $failureSignature
        }
    }
    catch {
        $failure = $_.Exception.Message
        if ($failure -cne $script:hs2WindowGuardLastFailure) {
            Write-WatchdogLog (
                "HS2 exclusive-window guard failed: {0}" -f $failure)
            $script:hs2WindowGuardLastFailure = $failure
        }
    }
}

function Invoke-VddWindowReturnProtection {
    if (Test-DesktopContinuityWorker) { return }
    if ($NoWindowPreservationPolicy) {
        return
    }

    $overlayProcess = Get-HS2OverlayProcess
    [int[]]$overlayProcessIds = @(
        if ($null -ne $overlayProcess) {
            [int]$overlayProcess.Id
        }
    )

    try {
        $guardArguments = @{}
        if ($overlayProcessIds.Count -gt 0) {
            $guardArguments.OverlayProcessIds = $overlayProcessIds
        }
        $result = Invoke-VddWindowReturnGuard @guardArguments
        $status = '{0}|main={1}|vdd={2}|expected-main=PHLC34B|expected-vdd=MTT1337' -f `
            [string]$result.Status,
            [string]$result.MainMonitorDevice,
            [string]$result.VddMonitorDevice
        if ($status -cne $script:vddWindowGuardLastStatus) {
            Write-WatchdogLog ('VDD window-return guard {0}' -f $status)
            $script:vddWindowGuardLastStatus = $status
        }

        $applied = @($result.AppliedActions)
        if ($applied.Count -gt 0) {
            Write-WatchdogLog (
                'VDD window-return guard corrected moved={0}' -f $applied.Count)
        }

        $failures = @($result.FailedActions)
        $failureSignature = if ($failures.Count -eq 0) {
            $null
        }
        else {
            @(
                $failures |
                    ForEach-Object {
                        '{0}:{1}:{2}' -f $_.Action, $_.ProcessId, $_.Hwnd
                    }
            ) -join ','
        }
        if ($failureSignature -cne $script:vddWindowGuardLastFailure) {
            if ($null -ne $failureSignature) {
                Write-WatchdogLog (
                    'VDD window-return guard correction failed actions={0}' -f `
                        $failureSignature)
            }
            $script:vddWindowGuardLastFailure = $failureSignature
        }
    }
    catch {
        $failure = $_.Exception.Message
        if ($failure -cne $script:vddWindowGuardLastFailure) {
            Write-WatchdogLog ('VDD window-return guard failed: {0}' -f $failure)
            $script:vddWindowGuardLastFailure = $failure
        }
    }
}

function Start-WatchdogParentLivenessGuard {
    $self = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -ErrorAction Stop
    $parentId = [int]$self.ParentProcessId
    if ($parentId -le 0) { throw "Unable to resolve TURZX watchdog parent process." }
    $parentStartTicks = (Get-Process -Id $parentId -ErrorAction Stop).StartTime.ToUniversalTime().Ticks
    [TURZX.SideScreen.WatchdogParentLiveness]::Start($parentId, $parentStartTicks)
}

function Stop-WatchdogParentLivenessGuard {
    [TURZX.SideScreen.WatchdogParentLiveness]::Stop()
}

function Test-DesktopContinuityWorker {
    return $null -ne $script:startupWindowGuardProcess -and
        -not $script:startupWindowGuardProcess.HasExited
}

function Start-HS2StartupWindowGuard {
    if ($NoWindowPreservationPolicy -or (Test-DesktopContinuityWorker)) { return }
    if ($null -ne $script:startupWindowGuardProcess) {
        if ($null -ne $script:startupWindowGuardErrorTask -and $script:startupWindowGuardErrorTask.IsCompleted) {
            $errorText = $script:startupWindowGuardErrorTask.GetAwaiter().GetResult()
            if (-not [string]::IsNullOrWhiteSpace($errorText)) {
                [IO.File]::WriteAllText($startupWindowGuardErrorPath, $errorText, [Text.UTF8Encoding]::new($false))
            }
        }
        Write-WatchdogLog ("desktop continuity worker exited code={0}; restarting existing child" -f $script:startupWindowGuardProcess.ExitCode)
        $script:startupWindowGuardProcess.Dispose()
        $script:startupWindowGuardProcess = $null
    }
    if (-not (Test-Path -LiteralPath $startupWindowGuardScript -PathType Leaf)) {
        throw "HS2 startup window guard script missing: $startupWindowGuardScript"
    }
    $parent = Get-Process -Id $PID -ErrorAction Stop
    $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $windowsPowerShell -PathType Leaf)) {
        throw "Windows PowerShell runtime missing: $windowsPowerShell"
    }
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $windowsPowerShell
    $start.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -ParentProcessId {1} -ParentStartTimeUtcTicks {2} -DurationSeconds 0 -PollMilliseconds 250' -f `
        $startupWindowGuardScript,$PID,$parent.StartTime.ToUniversalTime().Ticks
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardError = $true
    $script:startupWindowGuardProcess = [Diagnostics.Process]::Start($start)
    $script:startupWindowGuardErrorTask = $script:startupWindowGuardProcess.StandardError.ReadToEndAsync()
    Start-Sleep -Milliseconds 100
    if ($script:startupWindowGuardProcess.HasExited) {
        Write-WatchdogLog ("HS2 startup window guard exited early code={0}" -f $script:startupWindowGuardProcess.ExitCode)
    }
    else {
        Write-WatchdogLog ("desktop continuity worker started pid={0} pollMs=250 lifetime=parent; windows and play-only topology recovery" -f $script:startupWindowGuardProcess.Id)
    }
}

function Stop-HS2StartupWindowGuard {
    if ($null -eq $script:startupWindowGuardProcess) { return }
    if (-not $script:startupWindowGuardProcess.HasExited) {
        Stop-Process -Id $script:startupWindowGuardProcess.Id -Force -ErrorAction SilentlyContinue
    }
    $script:startupWindowGuardProcess.Dispose()
    $script:startupWindowGuardProcess = $null
}

function Get-TurzxMonotonicMilliseconds {
    # Environment.TickCount64 is unavailable in Windows PowerShell 5.1 on
    # this host, while the scheduled watchdog intentionally runs there.
    # Stopwatch is monotonic and is supported by both Windows PowerShell 5.1
    # and PowerShell 7, so sleep/resume or wall-clock changes cannot shorten
    # the bounded startup-heartbeat window.
    return [int64]((
            [System.Diagnostics.Stopwatch]::GetTimestamp() * 1000.0) /
        [System.Diagnostics.Stopwatch]::Frequency)
}

function Set-TurzxChildHeartbeatStartupWindow {
    param([AllowNull()][object]$Child)

    $script:turzxStackChild = $Child
    $script:turzxSerialFaultConsumed = $false
    $script:turzxSerialFaultRetryUtc = $null
    $script:childHeartbeatObserved = $false
    $script:streamHeartbeatFrame = 0
    $script:streamHeartbeatProgressMs = 0L
    $script:streamHeartbeatPublishedUtc = [DateTime]::MinValue
    if ($null -eq $Child) {
        $script:childHeartbeatStartupDeadlineMilliseconds = $null
        return $null
    }

    $script:childHeartbeatStartupDeadlineMilliseconds =
        (Get-TurzxMonotonicMilliseconds) + ([int64]$HeartbeatStartupGraceSeconds * 1000)
    return $Child
}

function Test-TurzxChildHeartbeatStartupDeadline {
    $deadline = $script:childHeartbeatStartupDeadlineMilliseconds
    $nowMs = Get-TurzxMonotonicMilliseconds
    if ($null -eq $deadline -or $nowMs -lt $deadline) { return $false }
    $graceMs = [int64]$HeartbeatStartupGraceSeconds * 1000
    if ($nowMs -ge $deadline + $graceMs) { return $true }

    # StartVideoStream runs inside the stack worker. Only stages completed by
    # this launch can extend the deadline, and only to twice the base window.
    $workerId = $script:turzxStackChild.Id
    $nowUtc = [DateTime]::UtcNow
    foreach ($line in @(Get-Content -LiteralPath $stackStdoutPath -Tail 40 -ErrorAction SilentlyContinue)) {
        if ($line -match "^stage=(?:[a-z-]+-done|stream-execute-start) pid=$workerId utc=(\S+)") {
            $stageUtc = [DateTimeOffset]::MinValue
            if ([DateTimeOffset]::TryParse($Matches[1], [ref]$stageUtc) -and
                $stageUtc.UtcDateTime -ge $script:turzxStackStartedUtc -and $stageUtc.UtcDateTime -le $nowUtc) {
                $stageMs = ($stageUtc.UtcDateTime - $script:turzxStackStartedUtc).TotalMilliseconds
                if ($nowMs -lt $deadline + [Math]::Min($stageMs, $graceMs)) { return $false }
            }
        }
    }
    return $true
}

function Claim-TurzxRestartRequest {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $null
    }

    # Move the exact request out of the well-known path before handling it.
    # A repair request written while this one is running therefore remains at
    # $restartFlag for the next watchdog pass instead of being consumed here.
    $processingPath = "{0}.processing.{1}.{2}" -f `
        $Path, $PID, ([Guid]::NewGuid().ToString("N"))
    try {
        Move-Item -LiteralPath $Path -Destination $processingPath -ErrorAction Stop
        return $processingPath
    }
    catch {
        return $null
    }
}

function Start-Stack {
    param([string]$Reason, [switch]$StreamOnly, [switch]$StopProven, [switch]$CheckFrameProgress)
    if (-not $StreamOnly) {
        if (-not $StopProven) {
            $keepMetrics = $Reason -ne 'restart-request'
            if ((Stop-Stack -Reason ("pre-start/{0}" -f $Reason) -KeepMetrics:$keepMetrics `
                    -CheckFrameProgress:$CheckFrameProgress) -eq 'Recovered') { return }
        }
    }
    Write-WatchdogLog ("start stack reason={0} root={1} port={2} interval={3} hybrid={4} streamOnly={5}" -f `
        $Reason, $Root, $Port, $IntervalMs, $HybridRefresh.IsPresent, $StreamOnly.IsPresent)
    $arguments = @(
        "-NoProfile",
        "-ExecutionPolicy", "Bypass",
        "-File", $stackScript,
        "-Root", $Root,
        "-Port", $Port,
        "-IntervalMs", [string]$IntervalMs,
        "-SendTimeoutMs", [string]$SendTimeoutMs,
        "-DiffSendTimeoutMs", [string]$DiffSendTimeoutMs,
        "-MaxConsecutiveSendFailures", [string]$MaxConsecutiveSendFailures,
        "-FullResyncEveryFrames", [string]$FullResyncEveryFrames,
        "-BaselineBrightness", [string]$ActiveBrightness,
        "-PreviewIntervalSeconds", [string]$PreviewIntervalSeconds,
        "-MaxStackLogBytes", [string]$MaxStackLogBytes,
        "-MaxStreamLogBytes", [string]$MaxStreamLogBytes,
        "-LogBackupCount", [string]$LogBackupCount,
        "-Worker", "-WatchdogManaged"
    )
    if ($HybridRefresh) {
        $arguments += "-HybridRefresh"
    }
    if ($StreamOnly) { $arguments += "-StreamOnly" }
    # Gate the actual launch and its brightness restore with the suspend worker.
    if ($sleepReceiver) { [Threading.Monitor]::Enter($sleepReceiver.StackGate) }
    try {
        if ($sleepReceiver -and $sleepReceiver.Suspending) { return }
        # The hybrid sender restores brightness as it primes the first rendered
        # frame. Opening COM early would light up the previous session's image.
        if (-not $StreamOnly -and -not $HybridRefresh -and -not (Set-TurzxPanelBrightness -Brightness $ActiveBrightness)) {
            Write-WatchdogLog ("TURZX brightness restore failed reason={0}; starting stream for recovery" -f $Reason)
        }
        if ($sleepReceiver -and $sleepReceiver.Suspending) { return }
        foreach ($candidatePath in $heartbeatPaths) {
            Remove-Item -LiteralPath $candidatePath -Force -ErrorAction SilentlyContinue
        }
        $stackStartedUtc = [DateTime]::UtcNow
        $process = Start-HiddenProcess -FilePath "powershell.exe" -ArgumentList $arguments
        if ($sleepReceiver) { $sleepReceiver.StackProcess = $process }
    }
    finally { if ($sleepReceiver) { [Threading.Monitor]::Exit($sleepReceiver.StackGate) } }
    $script:turzxStackStartedUtc = $stackStartedUtc
    $script:turzxForceRestart = $false
    try { Set-Content -LiteralPath $childPidPath -Value $process.Id -Encoding ASCII }
    catch { Write-WatchdogLog ("stack child PID file write failed: {0}" -f $_.Exception.Message) }
    Write-WatchdogLog ("stack child pid={0}" -f $process.Id)
    return $process
}

function Invoke-TurzxStackRestartAttempt {
    param(
        [Parameter(Mandatory = $true)][string]$Reason,
        [ValidateRange(0, 300)][int]$DelaySeconds = 0,
        [switch]$StreamOnly,
        [switch]$StopProven,
        [switch]$CheckFrameProgress
    )

    if ($DelaySeconds -gt 0) {
        Start-Sleep -Seconds $DelaySeconds
    }
    try {
        if ($CheckFrameProgress -and (Test-TurzxStreamRecovered)) { return }
        $newChild = Start-Stack -Reason $Reason -StreamOnly:$StreamOnly -StopProven:$StopProven -CheckFrameProgress:$CheckFrameProgress
        if ($null -eq $newChild) { return }
        return [pscustomobject]@{
            Succeeded = $true
            Child = $newChild
            Error = $null
            ErrorType = $null
        }
    }
    catch {
        $errorType = $_.Exception.GetType().FullName
        $errorMessage = $_.Exception.Message
        Write-WatchdogLog ("stack restart deferred reason={0} type={1} error={2}; watchdog remains active" -f `
            $Reason, $errorType, $errorMessage)
        return [pscustomobject]@{
            Succeeded = $false
            Child = $null
            Error = $errorMessage
            ErrorType = $errorType
        }
    }
}

function Stop-TurzxMetricsRecovery {
    $worker = $script:metricsRecoveryProcess
    if ($null -eq $worker) { return }
    if (-not $worker.HasExited) {
        try { $worker.Kill() }
        catch { if (-not $worker.HasExited) { throw } }
        if (-not $worker.WaitForExit(1000)) { throw 'Metrics recovery worker exit not proven' }
    }
    $worker.Dispose()
    $script:metricsRecoveryProcess = $null
}

function Invoke-TurzxMetricsRecovery {
    param([switch]$Probe)

    $nowUtc = [DateTime]::UtcNow
    $elapsed = ($nowUtc - $script:metricsLastAttemptUtc).TotalSeconds
    $worker = $script:metricsRecoveryProcess
    if (-not $Probe) {
        $script:metricsHealthUnavailable = $null
        $script:metricsNextProbeMs = 0L
    }
    try {
        if ($null -ne $worker) {
            if ($worker.HasExited) {
                $script:metricsLastAttemptUtc = [DateTime]::UtcNow
                $exitCode = $worker.ExitCode
                Stop-TurzxMetricsRecovery
                $status = if ($exitCode -eq 0) { (Get-Content -LiteralPath $metricsRecoveryLogPath -Raw).Trim() } else { "worker exitCode=$exitCode" }
                if ($status -in @('blocked maintenance-in-progress', 'skipped watchdog paused')) {
                    # Maintenance did not finish. Recheck health and ownership on the next poll.
                    $script:metricsLastAttemptUtc = [DateTime]::MinValue
                    $script:metricsNextProbeMs = 0L
                }
                else { $script:metricsLastProcessId = 0 }
                Write-WatchdogLog ("metrics recovery {0}; stream remains running" -f $status)
            }
            elseif ($elapsed -ge 120) {
                $script:metricsLastAttemptUtc = [DateTime]::UtcNow
                $worker.Kill()
                Write-WatchdogLog 'metrics recovery worker timed out; termination requested'
            }
            return
        }
        if (-not $Probe -or $elapsed -lt 30) { return }
        $nowMs = Get-TurzxMonotonicMilliseconds
        if ($nowMs -lt $script:metricsNextProbeMs) { return }
        $script:metricsNextProbeMs = $nowMs + 5000
        $endpoint = Get-TurzxMetricsEndpoint -ConfigPath (Join-Path $scriptDir 'config.json')
        $progress = Get-TurzxMetricsProgress -Endpoint $endpoint
        $sequence = -1L
        $observedTicks = 0L
        if ($null -ne $progress) {
            $script:metricsHealthUnavailable = $null
            $script:metricsLastProcessId = $progress.ProcessId
            if ($progress.AgeSeconds -lt $turzxMetricsStallSeconds) { return }
            $sequence = $progress.Sequence
            $observedTicks = $nowUtc.Ticks
        }
        elseif ($script:metricsLastProcessId -eq 0 -or (Test-MetricsProcessActive -ProcessId $script:metricsLastProcessId)) {
            # One failed health request says nothing about sampling or process exit.
            if ($null -eq $script:metricsHealthUnavailable) {
                $script:metricsHealthUnavailable = @{ Ms = $nowMs; UtcTicks = $nowUtc.Ticks }
            }
            if ($nowMs - $script:metricsHealthUnavailable.Ms -lt $turzxMetricsStallSeconds * 1000 -or
                (Test-TurzxMetricsSnapshotRecent -OutDir $outDir)) { return }
            $observedTicks = $script:metricsHealthUnavailable.UtcTicks
        }
        # A previously reported PID that has exited yields a start-only probe (zero ticks).
        $script:metricsHealthUnavailable = $null
        $script:metricsLastAttemptUtc = [DateTime]::UtcNow
        $parentStartTicks = [Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime().Ticks
        $arguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File',
            (Join-Path $scriptDir 'MetricsEndpointPolicy.ps1'), '-RunTurzxMetricsRecoveryWorker',
            '-MetricsRecoveryParentId', [string]$PID, '-MetricsRecoveryParentStartTicks', [string]$parentStartTicks,
            '-MetricsRecoveryObservedProcessId', [string]$script:metricsLastProcessId, '-MetricsRecoveryObservedSequence', [string]$sequence,
            '-MetricsRecoveryObservedUtcTicks', [string]$observedTicks)
        $script:metricsRecoveryProcess = Start-HiddenProcess -FilePath 'powershell.exe' `
            -ArgumentList $arguments -RedirectStandardOutput $metricsRecoveryLogPath
    }
    catch {
        Write-WatchdogLog ("metrics recovery deferred; stream remains running: {0}" -f $_.Exception.Message)
    }
}

# Keep the renderer's stale snapshot status as a diagnostic.
function Get-TurzxSnapshotStaleDecision {
    param(
        [AllowEmptyString()][string]$SnapshotStatus,
        [int]$ConsecutiveFailures = 0,
        [ValidateRange(2, 20)][int]$Threshold = 5
    )

    $staleKind = if ($SnapshotStatus -match '^(stale|empty):') {
        [string]$Matches[1]
    }
    else {
        $null
    }
    if ([string]::IsNullOrWhiteSpace($staleKind)) {
        return [pscustomobject]@{
            IsStale = $false
            ConsecutiveFailures = 0
            Reason = "snapshot-fresh"
        }
    }

    $nextFailures = [Math]::Max(0, $ConsecutiveFailures) + 1
    return [pscustomobject]@{
        IsStale = $true
        ConsecutiveFailures = $nextFailures
        Reason = "snapshot-{0}-consecutive={1}/{2}" -f `
            $staleKind, $nextFailures, $Threshold
    }
}

function Get-StreamHeartbeatHealth {
    $candidates = @(
        $heartbeatPaths |
            Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } |
            ForEach-Object { Get-Item -LiteralPath $_ -ErrorAction SilentlyContinue } |
            Where-Object { $null -ne $_ } |
            Sort-Object LastWriteTimeUtc -Descending
    )
    if ($candidates.Count -eq 0) {
        return [pscustomobject]@{ Healthy = $false; Reason = "missing" }
    }

    $invalidReasons = @()
    $readBusy = $false
    $readBusyOnly = $true
    $hasReadableHeartbeat = $false
    $nowUtc = [DateTime]::UtcNow
    foreach ($item in $candidates) {
        $ageSeconds = ($nowUtc - $item.LastWriteTimeUtc).TotalSeconds
        $stale = $ageSeconds -gt $HeartbeatStaleSeconds
        if ($stale) {
            $invalidReasons += ("stale {0} ageSeconds={1:N1}" -f $item.Name, $ageSeconds)
            if ($hasReadableHeartbeat -or -not $HybridRefresh) { continue }
        }

        try {
            $heartbeatStream = [IO.File]::Open($item.FullName, [IO.FileMode]::Open,
                [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
            $heartbeatReader = $null
            try {
                $heartbeatReader = [IO.StreamReader]::new($heartbeatStream)
                $heartbeatText = $heartbeatReader.ReadToEnd()
            }
            finally {
                if ($null -ne $heartbeatReader) { $heartbeatReader.Dispose() }
                $heartbeatStream.Dispose()
            }
            $heartbeat = $heartbeatText | ConvertFrom-Json
            if ($null -eq $heartbeat.frame -or [int64]$heartbeat.frame -le 0) {
                if ($stale) { continue }
                $readBusyOnly = $false
                $invalidReasons += ("frame-invalid {0}" -f $item.Name)
                continue
            }
            $frameStatus = [string]$heartbeat.status
            $frameUtc = ([DateTimeOffset]$heartbeat.utc).UtcDateTime
            $readUtc = [DateTime]::UtcNow
            if ($heartbeat.port -ine $Port -or $frameUtc -lt $script:turzxStackStartedUtc -or $frameUtc -gt $readUtc) {
                $readBusyOnly = $false
                $invalidReasons += "unowned-heartbeat $($item.Name)"
                continue
            }
            # A terminal serial fault remains actionable for this child even after frame progress ages out.
            if (-not $hasReadableHeartbeat -and $HybridRefresh -and
                $heartbeat.PSObject.Properties['serial_fault'] -and
                $heartbeat.serial_fault -ceq 'endpoint-unresponsive' -and
                $frameStatus -ceq 'fatal' -and
                $heartbeat.transport_mode -ceq 'hybrid_diff_204_full_200' -and
                $heartbeat.send_attempted -is [bool] -and $heartbeat.send_attempted -and
                ($null -ne $script:turzxStackChild -or ($script:childHeartbeatObserved -and
                    [int64]$heartbeat.frame -gt $script:streamHeartbeatFrame -and $frameUtc -gt $script:streamHeartbeatPublishedUtc))) {
                return [pscustomobject]@{
                    Healthy = $false
                    Reason = 'serial-endpoint-unresponsive'
                    SerialEndpointFault = $true
                }
            }
            $hasReadableHeartbeat = $true
            $frameAgeMs = ($readUtc - $frameUtc).TotalMilliseconds
            if ($stale -or $frameAgeMs -ge ($HeartbeatStaleSeconds * 1000L)) {
                $invalidReasons += "stale-frame $($item.Name)"
                continue
            }
            $snapshotStatusProperty = $heartbeat.PSObject.Properties["snapshot_status"]
            $snapshotStatus = if ($null -eq $snapshotStatusProperty) {
                $null
            }
            else {
                [string]$snapshotStatusProperty.Value
            }
            if ($frameStatus -ne "ok") {
                return [pscustomobject]@{
                    Healthy = $false
                    Reason = ("frame-status={0} error={1}" -f $frameStatus, [string]$heartbeat.error)
                }
            }
            $transportMode = [string]$heartbeat.transport_mode
            $expectedTransportMode = if ($HybridRefresh) { "hybrid_diff_204_full_200" } else { "verified_full_200" }
            if ($transportMode -ne $expectedTransportMode) {
                return [pscustomobject]@{
                    Healthy = $false
                    Reason = ("transport-unverified mode={0} expected={1}" -f $transportMode, $expectedTransportMode)
                }
            }
            if ($null -eq $heartbeat.send_attempted -or
                $null -eq $heartbeat.send_ms -or
                $null -eq $heartbeat.elapsed_ms -or
                $null -eq $heartbeat.period_ms) {
                return [pscustomobject]@{
                    Healthy = $false
                    Reason = "timing-missing"
                }
            }
            $sendAttempted = $heartbeat.send_attempted -is [bool] -and $heartbeat.send_attempted
            $sendMs = [int64]$heartbeat.send_ms
            $elapsedMs = [int64]$heartbeat.elapsed_ms
            $periodMs = [int64]$heartbeat.period_ms
            if (-not $sendAttempted) {
                return [pscustomobject]@{
                    Healthy = $false
                    Reason = "send-not-attempted"
                }
            }
            if ($sendMs -lt 0 -or $elapsedMs -lt 0 -or $periodMs -lt 0) {
                return [pscustomobject]@{
                    Healthy = $false
                    Reason = ("timing-invalid sendMs={0} elapsedMs={1} periodMs={2}" -f `
                        $sendMs, $elapsedMs, $periodMs)
                }
            }
            $sendLimitMs = $HeartbeatMaxSendMs
            $frameTransport = 'full_200'
            if ($HybridRefresh) {
                $frameTransport = [string]$heartbeat.frame_transport
                if ($frameTransport -ne "diff_204" -and $frameTransport -ne "full_200") {
                    return [pscustomobject]@{
                        Healthy = $false
                        Reason = ("frame-transport-invalid mode={0}" -f $frameTransport)
                    }
                }
                if ($frameTransport -eq "diff_204") {
                    $sendLimitMs = $DiffSendTimeoutMs
                }
                if ($FullResyncEveryFrames -gt 0) {
                    if ($null -eq $heartbeat.last_full_frame -or
                        $null -eq $heartbeat.full_resync_every_frames) {
                        return [pscustomobject]@{
                            Healthy = $false
                            Reason = "full-resync-missing"
                        }
                    }
                    $lastFullFrame = [int64]$heartbeat.last_full_frame
                    $reportedFullResyncEveryFrames = [int64]$heartbeat.full_resync_every_frames
                    $currentFrame = [int64]$heartbeat.frame
                    if ($reportedFullResyncEveryFrames -ne $FullResyncEveryFrames) {
                        return [pscustomobject]@{
                            Healthy = $false
                            Reason = ("full-resync-config-mismatch reported={0} expected={1}" -f `
                                $reportedFullResyncEveryFrames, $FullResyncEveryFrames)
                        }
                    }
                    if ($lastFullFrame -le 0 -or
                        $lastFullFrame -gt $currentFrame -or
                        ($currentFrame - $lastFullFrame) -ge $FullResyncEveryFrames) {
                        return [pscustomobject]@{
                            Healthy = $false
                            Reason = ("full-resync-overdue frame={0} lastFullFrame={1} limit={2}" -f `
                                $currentFrame, $lastFullFrame, $FullResyncEveryFrames)
                        }
                    }
                }
            }
            $nowMs = Get-TurzxMonotonicMilliseconds
            $advanced = [int64]$heartbeat.frame -gt $script:streamHeartbeatFrame
            if ($advanced) {
                $script:streamHeartbeatFrame = [int64]$heartbeat.frame
                $script:streamHeartbeatProgressMs = $nowMs - [int64]$frameAgeMs
                $script:streamHeartbeatPublishedUtc = $frameUtc
            }
            $idleMs = $nowMs - $script:streamHeartbeatProgressMs
            if ($idleMs -ge ($HeartbeatStaleSeconds * 1000L)) {
                return [pscustomobject]@{ Healthy = $false; Reason = "frame-not-advancing frame=$($heartbeat.frame) idleMs=$idleMs" }
            }
            $timingWarning = $null
            if ($sendMs -gt $sendLimitMs) {
                $timingWarning = "send-overrun sendMs=$sendMs limitMs=$sendLimitMs"
            }
            if ($elapsedMs -gt $HeartbeatMaxElapsedMs -or
                $periodMs -gt $HeartbeatMaxPeriodMs) {
                $timingWarning = "frame-overrun elapsedMs=$elapsedMs/$HeartbeatMaxElapsedMs periodMs=$periodMs/$HeartbeatMaxPeriodMs"
            }
            if ($timingWarning -and $advanced) {
                Write-WatchdogLog "heartbeat progress resumed frame=$($heartbeat.frame) transport=$frameTransport timing=$timingWarning; restart suppressed"
            }
            return [pscustomobject]@{
                Healthy = $true
                Advanced = $advanced
                Reason = ("frame={0} source={1}" -f [int64]$heartbeat.frame, $item.Name)
                SnapshotStatus = $snapshotStatus
            }
        }
        catch {
            if ($stale) { continue }
            $cause = $_.Exception.GetBaseException()
            if ($cause -is [IO.IOException] -and ($cause.HResult -band 0xffff) -in @(32, 33)) { $readBusy = $true }
            else { $readBusyOnly = $false }
            $invalidReasons += ("invalid {0}: {1}" -f $item.Name, $_.Exception.Message)
        }
    }

    # A sharing violation says nothing about frame progress. Keep the existing
    # 15-second deadline from the last observed advancing frame, without renewing it.
    $nowMs = Get-TurzxMonotonicMilliseconds
    if ($readBusy -and $readBusyOnly -and $script:streamHeartbeatFrame -gt 0 -and
        ($nowMs - $script:streamHeartbeatProgressMs) -lt ($HeartbeatStaleSeconds * 1000L)) {
        return [pscustomobject]@{ Healthy = $false; Pending = $true; Reason = ($invalidReasons -join "; ") }
    }
    return [pscustomobject]@{
        Healthy = $false
        Reason = ($invalidReasons -join "; ")
    }
}

function Get-TurzxWatchdogHeartbeat {
    $previousFrame = $script:streamHeartbeatFrame
    $health = Get-StreamHeartbeatHealth
    if ($health.Healthy) {
        if ($null -eq $script:turzxStackChild -and -not $script:childHeartbeatObserved -and
            ($previousFrame -eq 0 -or -not $health.Advanced)) {
            # A stopped stream leaves a recent frame behind during a quick restart.
            if (-not [Diagnostics.Process]::GetProcessesByName('TURZX.SideScreen.Stream').Length) {
                return [pscustomobject]@{ Healthy = $false; Reason = 'stream-exited' }
            }
            return [pscustomobject]@{ Healthy = $false; Pending = $true; Reason = 'orphan-frame-awaiting-progress' }
        }
        $script:childHeartbeatObserved = $true
    }
    return $health
}

function Test-TurzxStreamRecovered {
    if ($script:turzxForceRestart) { return $false }
    $health = Get-TurzxWatchdogHeartbeat
    return ($health.Healthy -or $health.PSObject.Properties['Pending'] -or
        (-not $script:turzxSerialFaultConsumed -and $health.PSObject.Properties['SerialEndpointFault']) -or
        ($null -ne $script:turzxStackChild -and -not $script:turzxStackChild.HasExited -and
            -not $script:childHeartbeatObserved -and -not (Test-TurzxChildHeartbeatStartupDeadline)))
}

function Stop-OtherWatchdogs {
    param([string]$Reason)

    $filter = "(Name='powershell.exe' OR Name='pwsh.exe') AND CommandLine LIKE '%StartSideScreenWatchdog.ps1%'"
    $candidates = @(Get-CimInstance Win32_Process -Filter $filter -Property Name,ProcessId,CommandLine,CreationDate `
        -OperationTimeoutSec $StopProcessSnapshotTimeoutSeconds -ErrorAction Stop)
    foreach ($candidate in $candidates) {
        if ($candidate.ProcessId -eq $PID -or -not (Test-OwnedStreamParent $candidate $scriptDir 'StartSideScreenWatchdog.ps1')) { continue }
        $process = $null
        try {
            $process = Get-SnapshotProcess $candidate
            if ($null -eq $process) { continue }
            Write-WatchdogLog ("stopping old watchdog PID={0} reason={1}" -f $candidate.ProcessId, $Reason)
            $process.Kill()
            if (-not $process.WaitForExit(1500)) { Write-WatchdogLog "old watchdog PID=$($candidate.ProcessId) has not exited" }
        }
        catch { Write-WatchdogLog "old watchdog PID=$($candidate.ProcessId) stop failed: $($_.Exception.Message)" }
        finally { if ($process) { $process.Dispose() } }
    }
}

$watchdogMutexName = "Global\TURZX.SideScreen.Watchdog"
$watchdogMutexAcquired = $false
$watchdogMutex = $null
try {
    # Local System's short boot write can deny a cross-account open. Retry
    # here instead of exiting into the launcher's 30-second crash backoff.
    $mutexWait = [Diagnostics.Stopwatch]::StartNew()
    while (-not $watchdogMutex) {
        try { $watchdogMutex = [Threading.Mutex]::new($false, $watchdogMutexName) }
        catch [UnauthorizedAccessException] {
            if ($mutexWait.ElapsedMilliseconds -ge 12000) { throw }
            Start-Sleep -Milliseconds 100
        }
    }
    try { $watchdogMutexAcquired = $watchdogMutex.WaitOne(12000) }
    catch [Threading.AbandonedMutexException] { $watchdogMutexAcquired = $true }
}
catch {
    Write-WatchdogLog ("failed to create watchdog mutex: {0}" -f $_.Exception.Message)
    exit 1
}

if (-not $watchdogMutexAcquired) {
    Write-WatchdogLog "duplicate watchdog detected; keeping existing instance"
    $watchdogMutex.Dispose()
    exit 0
}

Start-WatchdogParentLivenessGuard
Set-Content -LiteralPath $watchdogPidPath -Value $PID -Encoding ASCII
try {
    $watchdogProcess = Get-Process -Id $PID -ErrorAction Stop
    if ($watchdogProcess.PriorityClass -in @(
        [Diagnostics.ProcessPriorityClass]::Idle,
        [Diagnostics.ProcessPriorityClass]::BelowNormal,
        [Diagnostics.ProcessPriorityClass]::Normal)) {
        $watchdogProcess.PriorityClass = [Diagnostics.ProcessPriorityClass]::AboveNormal
    }
    Write-WatchdogLog ("watchdog process priority={0}" -f $watchdogProcess.PriorityClass)
}
catch {
    Write-WatchdogLog ("watchdog priority warning: {0}" -f $_.Exception.Message)
}

Stop-OtherWatchdogs -Reason "watchdog-start"
Remove-Item -LiteralPath $pausedPath -Force -ErrorAction SilentlyContinue
Write-WatchdogLog "cleared paused flag at watchdog start"
Write-WatchdogLog "TURZX heartbeat policy=frame-progress staleSeconds=$HeartbeatStaleSeconds overruns=diagnostic read-busy=deferred stopRecheck=after-snapshot stopTimeoutSeconds=$StopStackTimeoutSeconds"
Write-WatchdogLog "TURZX serial fault recovery policy=serial-fault-heartbeat-v1 restart=stream-only"

if (-not $NoPowerEvents) {
    try {
        $sleepReceiver = Start-SideScreenSleepReceiver -Side $scriptDir -Root $Root -Port $script:turzxPinnedPort `
            -ServicePort $LConnectServicePort -BindingPath $hs2UsbTopologyBindingPath
        Write-WatchdogLog "registered native WM_POWERBROADCAST window for suspend/resume"
    }
    catch {
        Write-WatchdogLog ("native suspend/resume window unavailable: {0}" -f $_.Exception.Message)
    }
}
Write-WatchdogLog ("display power policy=hs2-preserve-current-mode-then-verified-secondary/turzx-brightness-123 activeBrightness={0} lconnectPort={1}" -f `
    $ActiveBrightness, $LConnectServicePort)
Write-WatchdogLog (
    "TURZX exact serial recovery=enabled identity=VID_0525&PID_A4A7 failureThreshold={0} retrySeconds={1} waitSeconds={2}" -f `
        $TurzxSerialRecoveryFailureThreshold,
        $TurzxSerialRecoveryRetrySeconds,
        $TurzxSerialRecoveryWaitSeconds)
Write-WatchdogLog ("HS2 secondary promotion graceSeconds={0} mode=one-attempt-per-startup-or-resume-epoch" -f `
    $HS2SecondaryPromotionGraceSeconds)
Write-WatchdogLog ("HS2 overlay watchdog=secondary-verified-only retrySeconds={0}" -f $HS2OverlayRetrySeconds)
Write-WatchdogLog (
    "HS2 native recovery=enabled retrySeconds={0} verifySeconds={1}" -f `
        $HS2ActiveRetrySeconds,
        $HS2ActiveVerifySeconds)
Write-WatchdogLog (
    "Wallpaper Engine render recovery=topology-or-primary-only probeSeconds={0} stabilitySeconds={1} cooldownSeconds={2}; HDR-only changes are ignored" -f `
        $WallpaperDisplayProbeSeconds,
        $WallpaperDisplayStabilitySeconds,
        $WallpaperRenderRebindCooldownSeconds)

$child = Set-TurzxChildHeartbeatStartupWindow -Child $null
$consecutiveFailures = 0
$heartbeatFailures = 0
$snapshotStaleHeartbeats = 0
$turzxSuspended = $false
try {
    Write-WatchdogLog "HS2 ordinary-window protection starts before controller and overlay verification"
    Start-HS2StartupWindowGuard
    # Let the serial panel render while the independent USB display is verified.
    if (-not (Test-Path -LiteralPath $restartFlag -PathType Leaf) -and (Update-TurzxPanelConnection) -ne 'Waiting') {
        $initialAttempt = Invoke-TurzxStackRestartAttempt -Reason "watchdog-start" -CheckFrameProgress
        if ($null -ne $initialAttempt) {
            $child = Set-TurzxChildHeartbeatStartupWindow -Child $initialAttempt.Child
            if (-not $initialAttempt.Succeeded) { $consecutiveFailures = 1 }
        }
    }
    Invoke-HS2ExclusiveWindowProtection
    Invoke-VddWindowReturnProtection
    Set-ActiveDisplayState -Reason "watchdog-start"
    Invoke-HS2OverlayHealthCheck
    Invoke-HS2ExclusiveWindowProtection
    Invoke-VddWindowReturnProtection
    Invoke-WallpaperEngineDisplayRecovery
    while ($true) {
        Start-HS2StartupWindowGuard
        $eventType = 0
        if ($sleepReceiver) {
            $eventType = $sleepReceiver.WaitForEvent($PollSeconds * 1000)
        }
        else {
            Start-Sleep -Seconds $PollSeconds
        }

        if ($eventType) {
            try {
                Write-WatchdogLog ("power event type={0}" -f $eventType)
                if ($eventType -eq 4) {
                    # A new suspend starts a new power epoch.  Do not let a
                    # resume handled just before this suspend suppress the
                    # next real resume as though it were the duplicate
                    # 7/18 notification from the earlier epoch.
                    $script:hs2LastResumeHandledUtc = [DateTime]::MinValue
                    $turzxSuspended = $true
                    $script:hs2DisplayStateDesiredActive = $false
                    $script:hs2DisplayStateActive = $false
                    $child = Set-TurzxChildHeartbeatStartupWindow -Child $null
                    $heartbeatFailures = 0
                    $snapshotStaleHeartbeats = 0
                }
                elseif ($eventType -eq 7 -or $eventType -eq 18) {
                    $resumeNowUtc = [DateTime]::UtcNow
                    $resumeDecision = Get-HS2ResumeEventDecision `
                        -EventType $eventType `
                        -LastHandledUtc $script:hs2LastResumeHandledUtc `
                        -NowUtc $resumeNowUtc `
                        -MergeSeconds 30
                    if ($resumeDecision.Action -eq "Ignore") {
                        Write-WatchdogLog (
                            "duplicate resume event type={0} ignored mergeRemainingSeconds={1:N0}" -f `
                                $eventType,
                                $resumeDecision.RetryAfterSeconds)
                    }
                    else {
                        $script:hs2LastResumeHandledUtc = $resumeNowUtc
                        $turzxSuspended = $false
                        $script:turzxForceRestart = $true
                        $script:turzxCircuit = $null
                        $consecutiveFailures = 0
                        Remove-Item -LiteralPath $pausedPath -Force -ErrorAction SilentlyContinue
                        try {
                            Stop-Stack -Reason "resume"
                        }
                        catch {
                            Write-WatchdogLog ("resume stop proof deferred type={0} error={1}; watchdog remains active" -f `
                                $_.Exception.GetType().FullName, $_.Exception.Message)
                            $child = Set-TurzxChildHeartbeatStartupWindow -Child $null
                            continue
                        }
                        Start-Sleep -Seconds $ResumeDelaySeconds
                        Set-ActiveDisplayState -Reason ("resume-event-{0}" -f $eventType)
                        if ((Update-TurzxPanelConnection) -eq 'Waiting') { continue }
                        $resumeAttempt = Invoke-TurzxStackRestartAttempt -Reason ("resume-event-{0}" -f $eventType) -StopProven
                        $child = Set-TurzxChildHeartbeatStartupWindow -Child $resumeAttempt.Child
                        if (-not $resumeAttempt.Succeeded) { $consecutiveFailures++ }
                        $heartbeatFailures = 0
                        $snapshotStaleHeartbeats = 0
                    }
                }
            }
            catch {
                Write-WatchdogLog ("power event handling deferred type={0} error={1}; watchdog remains active" -f `
                    $_.Exception.GetType().FullName, $_.Exception.Message)
            }
        }

        if ($turzxSuspended -or ($sleepReceiver -and $sleepReceiver.Suspending)) { continue }
        $claimedRestartRequest = Claim-TurzxRestartRequest -Path $restartFlag
        if ($null -ne $claimedRestartRequest) {
            Write-WatchdogLog "restart request detected; recycling stack through active watchdog"
            try {
                if ($script:turzxCircuit) {
                    $script:turzxCircuit = $null
                    Remove-Item -LiteralPath $pausedPath -Force -ErrorAction SilentlyContinue
                }
                $script:turzxForceRestart = $true
                $consecutiveFailures = 0
                $heartbeatFailures = 0
                if ((Update-TurzxPanelConnection) -eq 'Waiting') { continue }
                $restartAttempt = Invoke-TurzxStackRestartAttempt -Reason "restart-request"
                $child = Set-TurzxChildHeartbeatStartupWindow -Child $restartAttempt.Child
                if (-not $restartAttempt.Succeeded) {
                    # Stop proof remains mandatory: never start another stack
                    # while the old endpoint owns the port.  This failed manual
                    # request is complete, so rejoin the existing cooldown path.
                    $consecutiveFailures = $MaxConsecutiveFailures - 1
                    Write-WatchdogLog "restart request deferred; entering existing child-unavailable cooldown path"
                }
                $snapshotStaleHeartbeats = 0
            }
            finally {
                Remove-Item -LiteralPath $claimedRestartRequest -Force -ErrorAction SilentlyContinue
            }
            continue
        }

        Invoke-TurzxMetricsRecovery -Probe:(-not $turzxSuspended -and -not (Test-Path -LiteralPath $pausedPath))
        Invoke-HS2ActiveMaintenance
        Invoke-HS2OverlayHealthCheck
        Invoke-HS2ExclusiveWindowProtection
        Invoke-VddWindowReturnProtection
        Invoke-WallpaperEngineDisplayRecovery

        if ($script:turzxCircuit) {
            $pending = $script:turzxCircuit
            $connection = Update-TurzxPanelConnection -CheckArrival
            if ($connection -ne 'Reconnected' -and (Get-TurzxMonotonicMilliseconds) -lt $pending.Deadline -and
                (Test-Path -LiteralPath $pausedPath)) { continue }
            $script:turzxCircuit = $null
            Remove-Item -LiteralPath $pausedPath -Force -ErrorAction SilentlyContinue
            $consecutiveFailures = $heartbeatFailures = $snapshotStaleHeartbeats = 0
            if ($connection -eq 'Waiting') { continue }
            Write-WatchdogLog "failure circuit closed connection=$connection; retrying stack"
            $attempt = Invoke-TurzxStackRestartAttempt -Reason ("failure-circuit/{0}" -f $pending.Reason) `
                -StopProven:$pending.StopProven -CheckFrameProgress:(-not $pending.StopProven)
            if ($null -ne $attempt) { $child = Set-TurzxChildHeartbeatStartupWindow -Child $attempt.Child }
            continue
        }

        $heartbeatHealth = Get-TurzxWatchdogHeartbeat
        if (-not $heartbeatHealth.Healthy -or $script:turzxWaitingForPanel) {
            $connection = Update-TurzxPanelConnection -CheckArrival:([bool]$heartbeatHealth.PSObject.Properties['SerialEndpointFault'] -or $null -ne $script:turzxSerialFaultRetryUtc)
            if ($connection -eq 'Waiting') { continue }
            if ($connection -eq 'Reconnected') {
                $script:turzxForceRestart = $true
                $attempt = Invoke-TurzxStackRestartAttempt -Reason 'panel-reconnected'
                if ($null -ne $attempt) { $child = Set-TurzxChildHeartbeatStartupWindow -Child $attempt.Child }
                $consecutiveFailures = $heartbeatFailures = $snapshotStaleHeartbeats = 0
                continue
            }
        }
        if ($script:turzxSerialFaultRetryUtc -gt [DateTime]::UtcNow) { continue }
        if ($null -ne $child -or $script:childHeartbeatObserved) {
            if ($null -ne $script:turzxSerialFaultRetryUtc -or
                (-not $script:turzxSerialFaultConsumed -and $heartbeatHealth.PSObject.Properties['SerialEndpointFault'])) {
                $script:turzxSerialFaultConsumed = $true
                $script:turzxSerialFaultRetryUtc = $null
                $serialFaultAttempt = Invoke-TurzxSerialFaultRecovery -Child $child
                if ($null -ne $serialFaultAttempt) {
                    $child = Set-TurzxChildHeartbeatStartupWindow -Child $serialFaultAttempt.Child
                    $consecutiveFailures = 0
                    $heartbeatFailures = 0
                    $snapshotStaleHeartbeats = 0
                    continue
                }
                if ($null -ne $script:turzxSerialFaultRetryUtc) { continue }
            }
        }

        $childExited = $null -ne $child -and $child.HasExited
        $heartbeatPending = $heartbeatHealth.PSObject.Properties['Pending']
        if (($null -eq $child -or $childExited) -and
            ($script:turzxForceRestart -or (-not $heartbeatHealth.Healthy -and -not $heartbeatPending))) {
            $consecutiveFailures++
            $reason = if ($childExited) { 'child-exit' } else { 'child-unavailable' }
            Write-WatchdogLog ("stack {0}; consecutiveFailures={1}" -f $reason, $consecutiveFailures)
            if ($consecutiveFailures -ge $MaxConsecutiveFailures) {
                Invoke-TurzxFailureCircuitBreaker -Reason $reason
                $consecutiveFailures = 0
                continue
            }
            else {
                $childAttempt = Invoke-TurzxStackRestartAttempt -Reason $reason -DelaySeconds 3 -CheckFrameProgress
            }
            if ($null -ne $childAttempt) {
                $child = Set-TurzxChildHeartbeatStartupWindow -Child $childAttempt.Child
                $heartbeatFailures = 0
                $snapshotStaleHeartbeats = 0
            }
            continue
        }
        if ($script:childHeartbeatObserved -or (Test-TurzxChildHeartbeatStartupDeadline)) {
            if ($heartbeatPending) {
                Write-WatchdogLog ("heartbeat read deferred; awaiting frame progress: {0}" -f $heartbeatHealth.Reason)
                $heartbeatFailures = 0
                continue
            }
            if ($heartbeatHealth.Healthy) {
                $previousSnapshotStaleHeartbeats = $snapshotStaleHeartbeats
                $snapshotDecision = Get-TurzxSnapshotStaleDecision `
                    -SnapshotStatus $heartbeatHealth.SnapshotStatus `
                    -ConsecutiveFailures $snapshotStaleHeartbeats `
                    -Threshold $MaxConsecutiveSnapshotStaleHeartbeats
                $snapshotStaleHeartbeats = $snapshotDecision.ConsecutiveFailures
                if ($snapshotDecision.IsStale -and
                    $snapshotDecision.ConsecutiveFailures -eq 1) {
                    Write-WatchdogLog (
                        "snapshot stale tolerated reason={0}" -f $snapshotDecision.Reason)
                }
                elseif ($snapshotDecision.IsStale -and
                    $snapshotDecision.ConsecutiveFailures -eq $MaxConsecutiveSnapshotStaleHeartbeats) {
                    Write-WatchdogLog (
                        "snapshot stale threshold reached reason={0}" -f $snapshotDecision.Reason)
                }
                if ($heartbeatFailures -gt 0) {
                    Write-WatchdogLog ("heartbeat recovered {0}" -f $heartbeatHealth.Reason)
                }
                elseif (-not $snapshotDecision.IsStale -and $previousSnapshotStaleHeartbeats -gt 0) {
                    Write-WatchdogLog ("snapshot recovered after consecutive={0}" -f $previousSnapshotStaleHeartbeats)
                }
                $heartbeatFailures = 0
                $consecutiveFailures = 0
            }
            if (-not $heartbeatHealth.Healthy) {
                if (-not $script:childHeartbeatObserved -and $heartbeatHealth.Reason -eq "missing") {
                    $consecutiveFailures++
                    Write-WatchdogLog (
                        "startup heartbeat deadline reached reason=missing; converging through failure circuit before another stack start")
                    Invoke-TurzxFailureCircuitBreaker -Reason "heartbeat-missing-startup"
                    continue
                }
                $heartbeatFailures++
                Write-WatchdogLog ("heartbeat unhealthy reason={0}; consecutiveHeartbeatFailures={1}" -f $heartbeatHealth.Reason, $heartbeatFailures)
                if ($heartbeatFailures -ge $MaxConsecutiveHeartbeatFailures) {
                    $consecutiveFailures++
                    if ($consecutiveFailures -ge $MaxConsecutiveFailures) {
                        Invoke-TurzxFailureCircuitBreaker -Reason 'heartbeat-stalls'
                        continue
                    }
                    $heartbeatAttempt = Invoke-TurzxStackRestartAttempt -Reason 'heartbeat-unhealthy' -DelaySeconds 3 -CheckFrameProgress
                    if ($null -eq $heartbeatAttempt) { continue }
                    $child = Set-TurzxChildHeartbeatStartupWindow -Child $heartbeatAttempt.Child
                    $heartbeatFailures = 0
                    $snapshotStaleHeartbeats = 0
                }
            }
        }
    }
}
finally {
    if ($script:turzxCircuit) { Remove-Item -LiteralPath $pausedPath -Force -ErrorAction SilentlyContinue }
    Stop-HS2StartupWindowGuard
    Stop-WatchdogParentLivenessGuard
    if ($sleepReceiver) { $sleepReceiver.Stop() }
    try {
        Stop-Stack -Reason "watchdog-exit"
    }
    catch {
        Write-WatchdogLog ("watchdog exit stop proof failed type={0} error={1}" -f `
            $_.Exception.GetType().FullName, $_.Exception.Message)
    }
    try {
        if ((Get-Content -Raw -LiteralPath $watchdogPidPath -ErrorAction Stop).Trim() -eq [string]$PID) {
            Remove-Item -LiteralPath $watchdogPidPath -Force -ErrorAction SilentlyContinue
        }
    }
    catch { }
    if ($watchdogMutex) {
        $watchdogMutex.ReleaseMutex()
        $watchdogMutex.Dispose()
    }
}
