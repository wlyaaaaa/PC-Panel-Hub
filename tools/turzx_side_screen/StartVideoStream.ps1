param(
    [string]$Root = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path,
    [string]$Port = "",
    [int]$IntervalMs = 3000,
    [int]$Frames = 0,
    [ValidateRange(3000, 60000)][int]$SendTimeoutMs = 10000,
    [ValidateRange(100, 5000)][int]$DiffSendTimeoutMs = 900,
    [ValidateRange(1, 10)][int]$MaxConsecutiveSendFailures = 1,
    [int]$FullResyncEveryFrames = 900,
    [ValidateRange(0, 255)][int]$BaselineBrightness = 255,
    [int]$PreviewIntervalSeconds = 45,
    [string]$PreviewDir,
    [string]$PythonPath,
    [string]$ExecutablePath,
    [switch]$Sample,
    [switch]$DryRun,
    [switch]$KeepMetrics,
    [switch]$SkipMetricsMaintenance,
    [switch]$HybridRefresh,
    [switch]$Diff,
    [switch]$AllowUnverifiedDifferentialProtocol
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$startupClock = [Diagnostics.Stopwatch]::StartNew()
function Write-StreamStartupStage {
    param([string]$Stage)
    Write-Host ('stage={0} pid={1} utc={2} elapsedMs={3}' -f $Stage, $PID, [DateTime]::UtcNow.ToString('o'), $startupClock.ElapsedMilliseconds)
}

Write-StreamStartupStage 'panel-device-policy-start'
. (Join-Path $PSScriptRoot 'PanelDevicePolicy.ps1')
Write-StreamStartupStage 'panel-device-policy-done'
Write-StreamStartupStage 'configured-port-start'
$Port = Get-TurzxConfiguredPort -Root $Root -Port $Port
Write-StreamStartupStage 'configured-port-done'
if ($Diff -and -not $DryRun -and -not $AllowUnverifiedDifferentialProtocol) {
    throw "Live differential command 204 is unverified. Production must use the full-frame transport."
}
if ($HybridRefresh -and $Diff) {
    throw "HybridRefresh is a distinct guarded mode; do not combine it with the legacy Diff switch."
}

if (-not $DryRun) {
    Write-StreamStartupStage 'serial-endpoint-verify-start'
    $Port = (Get-TurzxVerifiedSerialEndpoint -Port $PSBoundParameters['Port']).Port
    Write-StreamStartupStage 'serial-endpoint-verify-done'
    Write-StreamStartupStage 'stream-stopped-assert-start'
    Assert-TurzxStreamStopped
    Write-StreamStartupStage 'stream-stopped-assert-done'
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $scriptDir "HiddenProcessLauncher.ps1")
$outDir = Join-Path $scriptDir "out"
$hasExplicitExecutablePath = -not [string]::IsNullOrWhiteSpace($ExecutablePath)
$exePath = if ($hasExplicitExecutablePath) { $ExecutablePath } else { Join-Path $outDir "TURZX.SideScreen.Stream.exe" }
Write-StreamStartupStage 'metrics-policy-start'
. (Join-Path $PSScriptRoot 'MetricsEndpointPolicy.ps1')
Write-StreamStartupStage 'metrics-policy-done'
$metricsEndpoint = Get-TurzxMetricsEndpoint
$metricsHost = $metricsEndpoint.HostName
$metricsPort = $metricsEndpoint.Port
$metricsUrl = $metricsEndpoint.Url
if ([string]::IsNullOrWhiteSpace($PreviewDir)) {
    $PreviewDir = Join-Path $outDir "stream"
}

New-Item -ItemType Directory -Force -Path $outDir | Out-Null
New-Item -ItemType Directory -Force -Path $PreviewDir | Out-Null

if (!$hasExplicitExecutablePath) {
    $staleBuildCutoff = [DateTime]::UtcNow.AddDays(-1)
    Get-ChildItem -LiteralPath $outDir -File -Filter "TURZX.SideScreen.Stream.*.exe" -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTimeUtc -lt $staleBuildCutoff } |
        ForEach-Object {
            Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
        }
}

function Test-MetricsEndpointReady {
    try {
        $healthUri = [UriBuilder]::new($metricsUrl)
        $healthUri.Path = '/health'
        $healthUri.Query = ''
        $probe = Invoke-WebRequest -UseBasicParsing -Uri $healthUri.Uri -TimeoutSec 2
        $health = $probe.Content | ConvertFrom-Json
        if ($probe.StatusCode -ne 200 -or $health.service -ne 'turzx-metrics' -or $health.status -ne 'ok') {
            return $false
        }
        $ownership = Get-TurzxMetricsEndpointOwnership -SideRoot $scriptDir -Endpoint $metricsEndpoint
        if (-not $ownership.Managed) {
            Write-Warning ('metrics endpoint is live but source is not verified: {0}; existing listener is preserved' -f $ownership.Reason)
            return $false
        }
        return $true
    }
    catch {
        return $false
    }
}

Write-StreamStartupStage 'csc-select-start'
$frameworkDir = Join-Path $env:WINDIR "Microsoft.NET\Framework64\v4.0.30319"
$frameworkCsc = Join-Path $frameworkDir 'csc.exe'
$cscCommand = Get-Command csc -ErrorAction SilentlyContinue
$cscPath = $null
if ($null -ne $cscCommand) {
    $cscPath = $cscCommand.Source
}
if ([string]::IsNullOrWhiteSpace($cscPath) -and (Test-Path -LiteralPath $frameworkCsc)) {
    $cscPath = $frameworkCsc
}
if ([string]::IsNullOrWhiteSpace($cscPath)) {
    throw "csc.exe not found."
}
Write-StreamStartupStage 'csc-select-done'

$usePrimaryOutput = !$hasExplicitExecutablePath
if ($DryRun -and $usePrimaryOutput -and [IO.File]::Exists($exePath) -and
    (Get-Process 'TURZX.SideScreen.Stream' -ErrorAction SilentlyContinue)) {
    try {
        # An elevated stream's process path is unavailable to ordinary dry runs.
        # Check whether this exact file is in use instead of guessing from its name.
        $probe = [IO.File]::Open($exePath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        $probe.Dispose()
    }
    catch [IO.IOException], [UnauthorizedAccessException] {
        $exePath = Join-Path $outDir ("TURZX.SideScreen.Stream.{0}.exe" -f $PID)
        $usePrimaryOutput = $false
    }
}

$sources = @(
    (Join-Path $scriptDir "SnapshotModels.cs"),
    (Join-Path $scriptDir "TURZX.SideScreen.Renderer.cs"),
    (Join-Path $scriptDir "TURZX.SideScreen.TurzxHelperSender.cs"),
    (Join-Path $scriptDir "TURZX.SideScreen.Stream.cs")
)
$compileOptions = @('/nologo', '/codepage:65001', '/utf8output', '/target:exe')
$references = @('System.dll', 'System.Core.dll', 'System.Drawing.dll', 'System.Net.Http.dll', 'System.Runtime.Serialization.dll', 'System.Xml.dll')
$useFrameworkCompiler = $cscPath -ieq $frameworkCsc
if ($useFrameworkCompiler) {
    # Eliminate implicit references from csc.rsp and the compiler's search path.
    $compileOptions += @('/noconfig', '/nostdlib+')
    $references = @((@('mscorlib.dll') + $references) | ForEach-Object { Join-Path $frameworkDir $_ })
}
$compileOptions += @($references | ForEach-Object { '/r:' + $_ })
$cacheBuild = $usePrimaryOutput -and $useFrameworkCompiler
$reusable = $false
function Get-StreamBuildHash([string]$Path) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash([IO.File]::ReadAllBytes($Path))).Replace('-', '') }
    finally { $sha.Dispose() }
}
if ($cacheBuild) {
    $stampPath = "$exePath.build"
    $frameworkInputs = @($cscPath) + $references
    $compilerConfig = "$cscPath.config"
    if ([IO.File]::Exists($compilerConfig)) { $frameworkInputs += $compilerConfig }
    $getBuildKey = {
        # Avoid scanning the installed .NET binaries on the first frame's path.
        # Windows services these files. Check project sources and output by content.
        $framework = foreach ($path in $frameworkInputs) {
            $info = [IO.FileInfo]::new($path)
            '{0} {1} {2}' -f $info.Length, $info.LastWriteTimeUtc.Ticks, $path
        }
        $hashes = foreach ($path in $sources) { '{0} {1}' -f (Get-StreamBuildHash $path), $path }
        return (($compileOptions + $framework + $hashes) -join [char]10)
    }
    $buildKey = & $getBuildKey
    if ((Test-Path -LiteralPath $stampPath -PathType Leaf) -and (Test-Path -LiteralPath $exePath -PathType Leaf)) {
        try {
            $artifactHash = Get-StreamBuildHash $exePath
            $reusable = [IO.File]::ReadAllText($stampPath) -ceq ($artifactHash + [char]10 + $buildKey)
        }
        catch {
            # A missing, unreadable, or incomplete cache entry is a build miss.
        }
    }
}

if ($reusable) {
    Write-StreamStartupStage 'csc-reuse-done'
}
else {
    $buildDir = $null
    $buildPath = $exePath
    try {
        if ($cacheBuild) {
            $buildDir = Join-Path $outDir ('build-' + $PID)
            $buildPath = Join-Path $buildDir ([IO.Path]::GetFileName($exePath))
            [IO.Directory]::CreateDirectory($buildDir) | Out-Null
        }
        Write-StreamStartupStage 'csc-compile-start'
        & $cscPath @compileOptions "/out:$buildPath" $sources
        if ($LASTEXITCODE -ne 0) {
            throw "csc failed with exit code $LASTEXITCODE"
        }
        if ($cacheBuild) {
            if ((& $getBuildKey) -cne $buildKey) { throw 'Stream build inputs changed during compilation.' }
            $artifactHash = Get-StreamBuildHash $buildPath
            if ([IO.File]::Exists($exePath)) { [IO.File]::Replace($buildPath, $exePath, [NullString]::Value) }
            else { [IO.File]::Move($buildPath, $exePath) }
            try { [IO.File]::WriteAllText($stampPath, ($artifactHash + [char]10 + $buildKey)) }
            catch { Write-Warning "Stream build reuse unavailable: $($_.Exception.Message)" }
        }
        Write-StreamStartupStage 'csc-compile-done'
    }
    finally {
        if ($buildDir) {
            Remove-Item -LiteralPath $buildPath -Force -ErrorAction SilentlyContinue
            try { [IO.Directory]::Delete($buildDir) } catch [IO.IOException] { }
        }
    }
}

$agentProcess = $null
if (!$Sample -and !$DryRun -and !$SkipMetricsMaintenance) {
    Write-StreamStartupStage 'metrics-ready-maintenance-start'
    try {
        if (-not (Test-MetricsEndpointReady)) {
            $maintenance = Invoke-TurzxMetricsAgentMaintenance -SideRoot $scriptDir -PythonPath $PythonPath
            $agentProcess = $maintenance.Process
            Write-Host ("metrics startup {0}; stream may use cached data" -f $maintenance.Status)
        }
    }
    catch { Write-Warning ("metrics startup deferred; stream may use cached data: {0}" -f $_.Exception.Message) }
    Write-StreamStartupStage 'metrics-ready-maintenance-done'
}

try {
    $argsList = @("--metrics-url", $metricsUrl, "--root", $Root, "--port", $Port, "--interval-ms", [string]$IntervalMs, "--frames", [string]$Frames, "--send-timeout-ms", [string]$SendTimeoutMs, "--diff-send-timeout-ms", [string]$DiffSendTimeoutMs, "--baseline-brightness", [string]$BaselineBrightness, "--max-consecutive-send-failures", [string]$MaxConsecutiveSendFailures, "--full-resync-every-frames", [string]$FullResyncEveryFrames, "--preview-dir", $PreviewDir, "--preview-interval-seconds", [string]$PreviewIntervalSeconds)
    if ($Sample) { $argsList += "--sample" }
    if ($DryRun) { $argsList += "--dry-run" }
    if ($HybridRefresh) { $argsList += "--hybrid-refresh" }
    if ($Diff) { $argsList += "--diff" }
    if ($AllowUnverifiedDifferentialProtocol) { $argsList += "--allow-unverified-diff" }
    Write-StreamStartupStage 'stream-execute-start'
    $streamStartedUtc = [DateTimeOffset]::UtcNow.ToString('o')
    $streamExitCode = $null
    try {
        & $exePath @argsList
        $streamExitCode = $LASTEXITCODE
    }
    finally {
        # Windows PowerShell can throw on merged native stderr before returning an exit code.
        if ($streamExitCode -ne 0) {
            try {
                & pwsh -NoProfile -File (Join-Path $scriptDir 'PublishSerialFailureEvidence.ps1') `
                    -EvidencePath (Join-Path $PreviewDir 'serial-native-failure.json') -NotBefore $streamStartedUtc
            }
            catch { Write-Warning ("serial evidence publish failed: " + $_.Exception.Message) }
        }
    }
    if ($streamExitCode -ne 0) {
        throw "stream failed with exit code $streamExitCode"
    }
}
finally {
    if (!$KeepMetrics -and $agentProcess -and !$agentProcess.HasExited) {
        Stop-Process -Id $agentProcess.Id -Force
    }
}
