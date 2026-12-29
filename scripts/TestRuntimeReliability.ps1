param(
    [string]$Root = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$Root = (Resolve-Path -LiteralPath $Root).Path
$side = Join-Path $Root "tools\turzx_side_screen"
$streamSource = Get-Content -Raw -LiteralPath (Join-Path $side "TURZX.SideScreen.Stream.cs")
$senderSource = Get-Content -Raw -LiteralPath (Join-Path $side "TURZX.SideScreen.TurzxHelperSender.cs")
$streamStartPath = Join-Path $side "StartVideoStream.ps1"
$streamStart = Get-Content -Raw -LiteralPath $streamStartPath
$streamBackground = Get-Content -Raw -LiteralPath (Join-Path $side "StartVideoStreamBackground.ps1")
$stackStart = Get-Content -Raw -LiteralPath (Join-Path $side "StartSideScreenStack.ps1")
$watchdogStart = Get-Content -Raw -LiteralPath (Join-Path $side "StartSideScreenWatchdog.ps1")
$videoTest = Get-Content -Raw -LiteralPath (Join-Path $side "TestVideoStream.ps1")
$rendererTest = Get-Content -Raw -LiteralPath (Join-Path $side "TestRenderer.ps1")
$cadenceTestPath = Join-Path $side "TestStreamCadence.ps1"
$cadenceTest = Get-Content -Raw -LiteralPath $cadenceTestPath
$testEntry = Get-Content -Raw -LiteralPath (Join-Path $Root "scripts\test.ps1")
$runtimeCheck = Get-Content -Raw -LiteralPath (Join-Path $Root "scripts\check-runtime.ps1")
$startEntryPath = Join-Path $Root "scripts\start.ps1"
$startEntry = Get-Content -Raw -LiteralPath $startEntryPath
$installerEntry = Get-Content -Raw -LiteralPath (Join-Path $Root "scripts\install-startup-admin.ps1")
$fastRepairPath = Join-Path $Root "scripts\repair-panel.ps1"
$fastRepair = if (Test-Path -LiteralPath $fastRepairPath) { Get-Content -Raw -LiteralPath $fastRepairPath } else { '' }

# Hybrid refresh is the installed one-second production mode.  It must remain
# distinct from the legacy -Diff experiment and keep command 200 as a bounded
# startup/recovery baseline and explicit compatibility fallback.
foreach ($entry in @(
    @{ Name = "stack"; Text = $stackStart },
    @{ Name = "watchdog"; Text = $watchdogStart },
    @{ Name = "stream launcher"; Text = $streamStart }
)) {
    foreach ($pattern in @(
        '[switch]$HybridRefresh',
        '[int]$DiffSendTimeoutMs = 900',
        '[int]$FullResyncEveryFrames = 900'
    )) {
        if ($entry.Text -notmatch [regex]::Escape($pattern)) {
            throw ("{0} missing explicit hybrid refresh contract: {1}" -f $entry.Name, $pattern)
        }
    }
}
foreach ($pattern in @(
    '-HybridRefresh:$HybridRefresh',
    '-DiffSendTimeoutMs $DiffSendTimeoutMs'
)) {
    if ($stackStart -notmatch [regex]::Escape($pattern)) {
        throw "Stack worker must preserve the hybrid option into StartVideoStream: $pattern"
    }
}

foreach ($entry in @(
    @{ Name = "stack to watchdog"; Text = $stackStart; Flag = '"-HybridRefresh"' },
    @{ Name = "watchdog to worker"; Text = $watchdogStart; Flag = '"-HybridRefresh"' },
    @{ Name = "stream launcher to C#"; Text = $streamStart; Flag = '"--hybrid-refresh"' }
)) {
    if ($entry.Text -notmatch [regex]::Escape($entry.Flag)) {
        throw ("HybridRefresh was not propagated through {0}." -f $entry.Name)
    }
}

foreach ($entry in @(
    @{ Name = "stack"; Text = $stackStart; Flag = '"-DiffSendTimeoutMs"' },
    @{ Name = "watchdog"; Text = $watchdogStart; Flag = '"-DiffSendTimeoutMs"' },
    @{ Name = "stream launcher"; Text = $streamStart; Flag = '"--diff-send-timeout-ms"' }
)) {
    if ($entry.Text -notmatch [regex]::Escape($entry.Flag)) {
        throw ("DiffSendTimeoutMs was not propagated through {0}." -f $entry.Name)
    }
}

foreach ($pattern in @(
    '--hybrid-refresh',
    '--diff-send-timeout-ms',
    'hybrid_diff_204_full_200',
    'DefaultDifferentialSendTimeoutMilliseconds = 900',
    'ResolveRefreshIntervalMilliseconds',
    'ResolveTransportMode'
)) {
    if ($streamSource -notmatch [regex]::Escape($pattern)) {
        throw "C# stream missing hybrid refresh contract: $pattern"
    }
}
foreach ($pattern in @(
    'public int FullResyncEveryFrames = DefaultHybridFullResyncEveryFrames;',
    'ResolveFullBaselineRepeatCount(options.HybridRefresh, hasPreviousFrame)',
    'ShouldPrimeFullBaseline(options.HybridRefresh, hasPreviousFrame)',
    'DefaultHybridFullResyncEveryFrames = 900',
    'DefaultHybridWarmupFullResyncEveryFrames = 60',
    'DefaultHybridWarmupFullResyncUntilFrame = 180',
    'ShouldSendHybridWarmupFullFrame(frame, options.HybridRefresh, hasPreviousFrame)'
)) {
    if ($streamSource -notmatch [regex]::Escape($pattern)) {
        throw "Hybrid startup baseline contract is missing: $pattern"
    }
}
if ($streamSource -notmatch 'SendDiffWithTimeout[\s\S]{0,500}DiffSendTimeoutMs') {
    throw "Command 204 must use its dedicated bounded send path and 900ms budget."
}
foreach ($pattern in @(
    'HttpCompletionOption.ResponseContentRead',
    'RunWithHardDeadline<Snapshot>',
    'ManualResetEventSlim(false)',
    'Thread cancellationWorker',
    'work.Completed.Wait(timeoutMs)',
    'Timeout.InfiniteTimeSpan',
    'FetchSnapshotForTest',
    'RunHardDeadlineProbeForTest',
    'MaxResponseContentBufferSize = DefaultMaxMetricsPayloadBytes',
    'DefaultHttpTimeoutMs = 750',
    'DefaultHttpTimeoutMillisecondsForTest'
)) {
    if ($streamSource -notmatch [regex]::Escape($pattern)) {
        throw "Metrics fetch must enforce one total response deadline: $pattern"
    }
}
if ($streamSource -match 'serializer\.ReadObject\(response\.GetResponseStream\(\)\)' -or
    $streamSource -match 'HttpWebRequest') {
    throw "Metrics JSON must not deserialize directly from an unbounded network stream."
}
if ($senderSource -notmatch [regex]::Escape('SendDiffWithTimeout')) {
    throw "TURZX helper sender must expose a bounded command-204 send operation."
}
foreach ($pattern in @(
    '_abandoned = true;',
    'if (_abandoned)',
    'throw new InvalidOperationException(diffMessage);'
)) {
    if ($senderSource -notmatch [regex]::Escape($pattern) -and
        $streamSource -notmatch [regex]::Escape($pattern)) {
        throw "A command-204 timeout must abandon the blocked session and force worker exit: $pattern"
    }
}
if ($stackStart -notmatch [regex]::Escape('[int]$IntervalMs = 3000') -or
    $watchdogStart -notmatch [regex]::Escape('[int]$IntervalMs = 3000') -or
    $streamStart -notmatch [regex]::Escape('[int]$IntervalMs = 3000')) {
    throw "Explicit full-frame compatibility fallback must remain command 200 at 3000ms."
}
if ($installerEntry -notmatch [regex]::Escape('[switch]$HybridRefresh = $true')) {
    throw "Installed production task must default to one-second HybridRefresh."
}
if ($startEntry -notmatch [regex]::Escape('[switch]$HybridRefresh = $true')) {
    throw "Manual production start must default to one-second HybridRefresh."
}

foreach ($pattern in @(
    'Get-ScheduledTask',
    'Test-ScheduledTaskActionMode'
)) {
    if ($startEntry -notmatch [regex]::Escape($pattern)) {
        throw "Start entrypoint must validate the registered task action before running it: $pattern"
    }
}
if ($startEntry -notmatch 'if\s*\(\s*-not\s+\$modeMatches\s*\)[\s\S]{0,4000}schtasks\.exe\s+/Run') {
    throw "Start entrypoint must branch on task action mode before invoking schtasks /Run."
}

# A recoverable child/start failure must remain inside the long-lived watchdog.
# The 2026-08-15 incident froze the panel for hours because the first retry
# threw out of the main loop and the scheduled task did not relaunch it.
$restartTokens = $null
$restartParseErrors = $null
$restartAst = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $side "StartSideScreenWatchdog.ps1"),
    [ref]$restartTokens,
    [ref]$restartParseErrors)
if ($restartParseErrors.Count -gt 0) {
    throw "Unable to parse watchdog script for contained restart behavior."
}
$restartFunction = $restartAst.Find(
    {
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq "Invoke-TurzxStackRestartAttempt"
    },
    $true)
if ($null -eq $restartFunction) {
    throw "Watchdog must define Invoke-TurzxStackRestartAttempt."
}
. ([scriptblock]::Create($restartFunction.Extent.Text))
$script:restartAttemptCalls = 0
function Start-Stack {
    $script:restartAttemptCalls++
    if ($script:restartAttemptCalls -eq 1) { throw "synthetic start failure" }
    return [pscustomobject]@{ Id = 4242; HasExited = $false }
}
function Write-WatchdogLog { param([string]$Message) }
function Start-Sleep { param([int]$Seconds, [int]$Milliseconds) }
$failedAttempt = Invoke-TurzxStackRestartAttempt -Reason "test-first"
if ($failedAttempt.Succeeded -or $null -ne $failedAttempt.Child -or $failedAttempt.Error -notmatch "synthetic start failure") {
    throw "A failed stack restart must return a contained failure receipt without escaping the watchdog."
}
$successfulAttempt = Invoke-TurzxStackRestartAttempt -Reason "test-second"
if (-not $successfulAttempt.Succeeded -or $successfulAttempt.Child.Id -ne 4242) {
    throw "A later stack restart must recover after the contained failure."
}
$mainLoopStart = $watchdogStart.IndexOf(
    '$child = Set-TurzxChildHeartbeatStartupWindow -Child $null',
    [StringComparison]::Ordinal)
$mainLoopEnd = $watchdogStart.IndexOf('finally {', $mainLoopStart, [StringComparison]::Ordinal)
if ($mainLoopStart -lt 0 -or $mainLoopEnd -le $mainLoopStart) {
    throw "Unable to locate watchdog main loop for restart containment checks."
}
$mainLoopText = $watchdogStart.Substring($mainLoopStart, $mainLoopEnd - $mainLoopStart)
if ($mainLoopText -match '(?m)^\s*\$child\s*=\s*Start-Stack\s+-Reason') {
    throw "Watchdog main loop must not call Start-Stack without the contained restart adapter."
}
if ($watchdogStart -notmatch [regex]::Escape('Claim-TurzxRestartRequest -Path $restartFlag') -or
    $watchdogStart -notmatch [regex]::Escape('restart request deferred; entering existing child-unavailable cooldown path')) {
    throw "A failed manual restart request must be consumed once and rejoin the existing cooldown path."
}
foreach ($pattern in @(
    'Invoke-TurzxStackRestartAttempt',
    'stack restart deferred'
)) {
    if ($watchdogStart -notmatch [regex]::Escape($pattern)) {
        throw "Watchdog missing unattended restart containment contract: $pattern"
    }
}

$restartRequestFunction = $restartAst.Find(
    {
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq "Claim-TurzxRestartRequest"
    },
    $true)
if ($null -eq $restartRequestFunction) {
    throw "Watchdog must atomically claim a single restart request."
}
. ([scriptblock]::Create($restartRequestFunction.Extent.Text))
$restartRequestRoot = Join-Path ([IO.Path]::GetTempPath()) ("turzx-restart-request-{0}" -f [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $restartRequestRoot | Out-Null
try {
    $restartRequestPath = Join-Path $restartRequestRoot "restart-on-start.flag"
    [IO.File]::WriteAllText($restartRequestPath, "first-request", [Text.UTF8Encoding]::new($false))
    $claimedRestartRequest = Claim-TurzxRestartRequest -Path $restartRequestPath
    if ([string]::IsNullOrWhiteSpace($claimedRestartRequest) -or
        (Test-Path -LiteralPath $restartRequestPath) -or
        -not (Test-Path -LiteralPath $claimedRestartRequest)) {
        throw "The watchdog must claim the current restart request before attempting a recycle."
    }

    [IO.File]::WriteAllText($restartRequestPath, "second-request", [Text.UTF8Encoding]::new($false))
    Remove-Item -LiteralPath $claimedRestartRequest -Force -ErrorAction Stop
    if (-not (Test-Path -LiteralPath $restartRequestPath) -or
        [IO.File]::ReadAllText($restartRequestPath) -ne "second-request") {
        throw "Consuming a failed request must not erase a newer restart request."
    }
}
finally {
    Remove-Item -LiteralPath $restartRequestRoot -Recurse -Force -ErrorAction SilentlyContinue
}

# A stalled local CIM provider previously left the watchdog blocked inside
# pre-start for minutes.  Both the process enumeration and the watchdog's
# child StopSideScreenStack invocation must now have independently testable
# bounds, so an unavailable provider cannot turn into an unbounded restart.
$stopTokens = $null
$stopParseErrors = $null
$stopAst = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $side "StopSideScreenStack.ps1"),
    [ref]$stopTokens,
    [ref]$stopParseErrors)
if ($stopParseErrors.Count -gt 0) {
    throw "Unable to parse StopSideScreenStack.ps1 for bounded recovery behavior."
}
$processSnapshotFunction = $stopAst.Find(
    {
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq "Get-TurzxProcessSnapshot"
    },
    $true)
if ($null -eq $processSnapshotFunction) {
    throw "StopSideScreenStack must define Get-TurzxProcessSnapshot."
}
if ($processSnapshotFunction.Extent.Text -notmatch [regex]::Escape('-OperationTimeoutSec $TimeoutSeconds')) {
    throw "StopSideScreenStack must pass its bounded timeout to Get-CimInstance."
}
& {
    $side = "E:\owner's [%]\tools\turzx_side_screen"
    $weather = 'E:\test\turzx_weather_shim'
    $IncludeWatchdog = $false
    function Write-StopLog { param([string]$Message) }
    function Get-CimInstance {
        [CmdletBinding()]
        param(
            [string]$ClassName,
            [string]$Filter,
            [string[]]$Property,
            [uint32]$OperationTimeoutSec
        )
        $script:capturedCimTimeoutSeconds = $OperationTimeoutSec
        $script:capturedCimFilter = $Filter
        $script:capturedCimProperty = $Property
        throw "synthetic CIM provider timeout"
    }

    . ([scriptblock]::Create($processSnapshotFunction.Extent.Text))
    $snapshot = @(Get-TurzxProcessSnapshot -TimeoutSeconds 7 -RecordedIds @(62532))
    if ($snapshot.Count -ne 0 -or $script:capturedCimTimeoutSeconds -ne 7) {
        throw "A failed bounded process snapshot must fall back to an empty safe snapshot."
    }
    if ($script:capturedCimFilter -notlike '*ProcessId=62532' -or
        -not $script:capturedCimFilter.Contains("CommandLine LIKE '%E:\\owner\'s [[][%]]\\tools\\turzx[_]side[_]screen\\%'") -or
        ($script:capturedCimProperty -join ',') -ne 'Name,ProcessId,ParentProcessId,CommandLine,CreationDate,ExecutablePath') {
        throw 'The snapshot must query only project candidates and project identity columns.'
    }
    $activeStackGuard = $stopAst.EndBlock.Statements | Where-Object { $_.Extent.Text -match '^if .*\$recordedStackId.*\{' -and $_.Extent.Text -match 'Cannot verify active recorded stack process' }
    function Get-Process { [CmdletBinding()]param([int]$Id) if ($Id -eq 62532) { [pscustomobject]@{ProcessName='powershell'} } }
    $recordedStackId = 62532; $processSnapshot = $snapshot; $stopError = $null
    try { . ([scriptblock]::Create($activeStackGuard.Extent.Text)) } catch { $stopError = $_.Exception.Message }
    if ($stopError -notmatch 'active recorded stack process PID=62532') {
        throw 'A failed CIM snapshot must block restart while an old recorded stack can still launch a stream.'
    }
}

foreach ($query in $stopAst.FindAll({param($node) $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Get-CimInstance'}, $true)) {
    if (@($query.CommandElements | Where-Object { $_ -is [Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'OperationTimeoutSec' }).Count -ne 1) { throw 'Every stop-path CIM query needs an operation timeout.' }
}
$freshStreamQuery = $stopAst.EndBlock.Statements | Where-Object {
    $_ -is [Management.Automation.Language.IfStatementAst] -and $_.Extent.Text -match 'fresh-stream-cim-start'
}
& {
    $script:hasStream=$false; $script:cimCalls=0; $ProcessSnapshotTimeoutSeconds=7; $freshStreams=@()
    function Write-StopPhase {param($Phase)}
    function Get-Process { [CmdletBinding()]param($Name) if ($script:hasStream) { [pscustomobject]@{Id=62532} } }
    function Get-CimInstance {
        [CmdletBinding()]param($ClassName,$Filter,$Property,$OperationTimeoutSec)
        if ($Filter -ne "Name LIKE 'TURZX.SideScreen.Stream%.exe'" -or $OperationTimeoutSec -ne 7) { throw 'Remaining-stream lookup must retain its stream image family and timeout.' }
        $script:cimCalls++; [pscustomobject]@{ProcessId=62532}
    }
    . ([scriptblock]::Create($freshStreamQuery.Extent.Text))
    if ($script:cimCalls -ne 0) { throw 'Already exited streams must not incur another CIM lookup.' }
    $script:hasStream=$true
    . ([scriptblock]::Create($freshStreamQuery.Extent.Text))
    if ($script:cimCalls -ne 1 -or $freshStreams.Count -ne 1) { throw 'A remaining stream still needs fresh identity evidence before fallback.' }
}

$matchingStopFunction = $stopAst.Find({param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Stop-MatchingProcess'
}, $true)
& {
    $script:stopErrorLog = @()
    $processSnapshot = @([pscustomobject]@{ProcessId=62532;CommandLine='project metrics agent'})
    function Write-StopLog {param([string]$Message) $script:stopErrorLog += $Message}
    function Get-SnapshotProcess { param($Candidate) throw 'simulated stop denied' }
    . ([scriptblock]::Create($matchingStopFunction.Extent.Text))
    $attempted = @(Stop-MatchingProcess -Predicate {$true} -Reason 'metrics-agent')
    if ($attempted -notcontains 62532 -or ($script:stopErrorLog -join ' ') -notmatch 'failed to stop PID=62532') {
        throw 'A failed metrics stop must retain its PID for proof without aborting stream cleanup.'
    }
}

. (Join-Path $side 'MetricsEndpointPolicy.ps1')
$metricsStopProofFunction = $stopAst.Find(
    {
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq "Assert-ManagedMetricsAgentExitAndPortRelease"
    },
    $true)
$metricsCleanup = $stopAst.EndBlock.Statements | Where-Object {
    $_ -is [System.Management.Automation.Language.TryStatementAst] -and
    $_.Body.Extent.Text -match 'Assert-ManagedMetricsAgentExitAndPortRelease'
}
$stopSourceText = Get-Content -Raw -LiteralPath (Join-Path $side "StopSideScreenStack.ps1")
& {
    function Write-StopLog { param([string]$Message) }
    function Get-Process { param([int]$Id) return $null }
    function Test-MetricsProcessActive { param([int]$ProcessId) return $false }
    function Get-TurzxMetricsEndpoint { [pscustomobject]@{HostName='127.0.0.1';Port=18766} }
    function Test-MetricsEndpointBind { return $true }
    . ([scriptblock]::Create($metricsStopProofFunction.Extent.Text))
    Assert-ManagedMetricsAgentExitAndPortRelease -ProcessIds @(62532) -TimeoutSeconds 1
}
& {
    $script:metricsStopProofLog = @()
    function Write-StopLog { param([string]$Message) $script:metricsStopProofLog += $Message }
    function Get-Process {
        [CmdletBinding()]
        param([int]$Id)
        if ($Id -eq 62532) {
            return [pscustomobject]@{ Id = $Id }
        }
    }
    function Test-MetricsProcessActive { param([int]$ProcessId) return $true }
    function Get-TurzxMetricsEndpoint { [pscustomobject]@{HostName='127.0.0.1';Port=18766} }
    $script:metricsPortProbeError = 'simulated exclusive bind denied'
    function Test-MetricsEndpointBind { return $false }
    function Get-NetTCPConnection {
        [CmdletBinding()]
        param([string]$State, [int]$LocalPort)
        if ($LocalPort -ne 18766) { throw 'Port-owner evidence must use the configured metrics port.' }
        return [pscustomobject]@{ OwningProcess = 62532 }
    }
    . ([scriptblock]::Create($metricsStopProofFunction.Extent.Text))
    $failure = $null
    try {
        Assert-ManagedMetricsAgentExitAndPortRelease -ProcessIds @(62532) -TimeoutSeconds 1
    }
    catch {
        $failure = $_.Exception.Message
    }
    if ($failure -notmatch 'remainingPids=62532' -or
        $failure -notmatch 'metricsPort=18766 metricsPortOwners=62532' -or
        $failure -notmatch 'metricsPortProbeError=simulated exclusive bind denied' -or
        ($script:metricsStopProofLog -join "`n") -notmatch 'metrics stop proof failed') {
        throw "A persistent project metrics PID must report the exact PID and port-owner evidence."
    }
    $stoppedMetricsProcessIds = @(62532); $ProcessSnapshotTimeoutSeconds = 1; $KeepMetrics = $false
    . ([scriptblock]::Create($metricsCleanup.Extent.Text))
    if (($script:metricsStopProofLog -join ' ') -notmatch 'metrics cleanup deferred') { throw 'Collector failure must not block stream restart.' }
}

& {
    $KeepMetrics=$true; $script:metricsStopCalls=0; $script:metricsWaitCalls=0
    $processSnapshot=@([pscustomobject]@{ProcessId=62532;Name='python.exe';CommandLine="python.exe -u `"$side\metrics_agent.py`""})
    $fakeCollector = [pscustomobject]@{}
    $fakeCollector | Add-Member -MemberType ScriptMethod -Name Kill -Value { $script:metricsStopCalls++ }
    $fakeCollector | Add-Member -MemberType ScriptMethod -Name Dispose -Value {}
    function Write-StopLog {param($Message)}
    function Get-SnapshotProcess { param($Candidate) $fakeCollector }
    function Assert-ManagedMetricsAgentExitAndPortRelease {param($ProcessIds,$TimeoutSeconds) $script:metricsWaitCalls++}
    . ([scriptblock]::Create($matchingStopFunction.Extent.Text))
    $selection=$stopAst.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -eq '$stoppedMetricsProcessIds' }
    . ([scriptblock]::Create($selection.Extent.Text)); . ([scriptblock]::Create($metricsCleanup.Extent.Text))
    if ($script:metricsStopCalls -ne 0 -or $script:metricsWaitCalls -ne 0 -or $stoppedMetricsProcessIds.Count -ne 0) { throw 'Stream-only stop must preserve the collector and skip its exit proof.' }
    $KeepMetrics = $false
    $other = [pscustomobject]@{ProcessId=62533;Name='python.exe';CommandLine="python.exe -u `"$side-other\metrics_agent.py`""}
    $processSnapshot += $other
    . ([scriptblock]::Create($selection.Extent.Text))
    if ($script:metricsStopCalls -ne 1 -or ($stoppedMetricsProcessIds -join ',') -ne '62532') { throw 'A same-name collector in another project must be preserved.' }
}

$watchdogStopFunction = $restartAst.Find(
    {
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq "Stop-Stack"
    },
    $true)
if ($null -eq $watchdogStopFunction) {
    throw "Watchdog must define Stop-Stack."
}
& {
    $script:stopWaitMilliseconds = @()
    $script:stopLaunches = 0
    $script:stopKills = 0
    $script:testPermit = $null
    $script:streamRecovered = $false
    $fakeStopProcess = [pscustomobject]@{ Id=7171; HasExited=$false; ExitCode=0; FinishMs=35000; KillEnds=$false }
    $fakeStopProcess | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value {
        param([int]$Milliseconds)
        $script:stopWaitMilliseconds += $Milliseconds
        if ($Milliseconds -ge $this.FinishMs) { $this.HasExited = $true }
        return $this.HasExited
    }
    $fakeStopProcess | Add-Member -MemberType ScriptMethod -Name Kill -Value { $script:stopKills++; $this.HasExited = $this.KillEnds }
    $fakeStopProcess | Add-Member -MemberType ScriptMethod -Name Dispose -Value {}
    $trackedChild = [pscustomobject]@{ Id=4242; HasExited=$false }
    $trackedChild | Add-Member -MemberType ScriptMethod -Name Kill -Value { $this.HasExited = $true }
    $trackedChild | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { param($Milliseconds) $this.HasExited }
    function Write-WatchdogLog { param([string]$Message) }
    function Stop-TurzxMetricsRecovery {}
    function Test-TurzxStreamRecovered { $script:streamRecovered }
    function Start-HiddenProcess {
        [CmdletBinding()]
        param(
            [string]$FilePath,
            [object]$ArgumentList
        )
        $gateIndex = [array]::IndexOf($ArgumentList, '-RecoveryGate')
        if ($gateIndex -ge 0) {
            $gate = $ArgumentList[$gateIndex + 1]
            $ready = [Threading.EventWaitHandle]::OpenExisting("$gate.ready")
            $script:testPermit = [Threading.EventWaitHandle]::OpenExisting("$gate.permit")
            try { [void]$ready.Set() } finally { $ready.Dispose() }
        }
        elseif (-not $trackedChild.HasExited) { throw 'Explicit stop helper must wait for the old stack launcher to exit.' }
        $script:stopLaunches++
        $script:lastStopArguments = $ArgumentList
        return $fakeStopProcess
    }
    function Stop-Process { [CmdletBinding()]param([int]$Id,[switch]$Force) if ($Id -eq $trackedChild.Id) { $trackedChild.HasExited = $true } }

    $Root = 'C:\synthetic-turzx'
    $outDir = Join-Path $Root 'out'
    $stopScript = 'C:\synthetic-turzx\StopSideScreenStack.ps1'
    $StopProcessSnapshotTimeoutSeconds = 7
    $StopStackTimeoutSeconds = ($restartAst.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'StopStackTimeoutSeconds' }).DefaultValue.SafeGetValue()
    $script:turzxStackChild = $trackedChild
    . ([scriptblock]::Create($watchdogStopFunction.Extent.Text))
    Stop-Stack -Reason 'synthetic-busy-stop'
    if ($script:stopLaunches -ne 1 -or $script:stopKills -ne 0 -or $script:stopWaitMilliseconds.Count -ne 1) {
        throw 'A busy stop taking 35 seconds must finish on its first attempt.'
    }
    $fakeStopProcess.HasExited = $false
    $fakeStopProcess.FinishMs = [int]::MaxValue
    $timeoutError = $null
    try { Stop-Stack -Reason 'synthetic-timeout' } catch { $timeoutError = $_.Exception.Message }
    if ($StopStackTimeoutSeconds -ne 120 -or $script:stopWaitMilliseconds.Count -ne 3 -or $script:stopWaitMilliseconds[1] -gt 120000 -or
        $script:stopWaitMilliseconds[2] -ne 5000 -or
        $script:stopKills -ne 1 -or $timeoutError -notmatch 'did not exit') {
        throw 'A hung stop helper must be terminated at the hard deadline and given one bounded exit check.'
    }
    try { Stop-Stack -Reason 'synthetic-overlap' } catch { $timeoutError = $_.Exception.Message }
    if ($script:stopLaunches -ne 2 -or $timeoutError -notmatch 'Previous stop worker') {
        throw 'A live timed-out stop helper must prevent a second destructive worker.'
    }
    $fakeStopProcess.HasExited = $true
    $fakeStopProcess.ExitCode = 1; $stopFailure = $null
    try { Stop-Stack -Reason 'synthetic-proof-failure' } catch { $stopFailure = $_.Exception.Message }
    if ($stopFailure -notmatch 'exitCode=1') { throw 'A failed stream-stop proof must block stack restart.' }
    $fakeStopProcess.ExitCode = 0
    Stop-Stack -Reason 'synthetic-stream-exited'
    Stop-Stack -Reason 'synthetic-stream-exited' -KeepMetrics
    if ($script:lastStopArguments -notcontains '-KeepMetrics') { throw 'Watchdog must forward collector preservation to the stop script.' }
    foreach ($recovered in @($true, $false)) {
        $script:streamRecovered = $recovered
        $trackedChild.HasExited = $fakeStopProcess.HasExited = $false
        $fakeStopProcess.FinishMs = 35000
        $fakeStopProcess.KillEnds = $true
        try {
            $result = Stop-Stack -Reason 'synthetic-automatic-stop' -CheckFrameProgress
            if (($result -eq 'Recovered') -ne $recovered -or $trackedChild.HasExited -eq $recovered -or
                $script:testPermit.WaitOne(0) -eq $recovered -or -not $fakeStopProcess.HasExited) {
                throw 'The ready helper must stop only an unhealthy stack and must exit on either decision.'
            }
        }
        finally { if ($script:testPermit) { $script:testPermit.Dispose(); $script:testPermit = $null } }
    }
}

& {
    $startStack=$restartAst.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst]},$true) | Where-Object Name -eq 'Start-Stack'
    $prepare=[scriptblock]::Create($startStack.Body.EndBlock.Statements[0].Extent.Text)
    function Stop-Stack {param($Reason,[switch]$KeepMetrics,[switch]$CheckFrameProgress) $script:keptMetrics=$KeepMetrics.IsPresent}
    function Set-TurzxPanelBrightness {param($Brightness) $true}
    $StreamOnly=$StopProven=$CheckFrameProgress=$false; $ActiveBrightness=170
    foreach ($Reason in @('heartbeat-unhealthy','failure-circuit/heartbeat-stalls','restart-request')) {
        . $prepare
        $expected=$Reason -in @('heartbeat-unhealthy','failure-circuit/heartbeat-stalls')
        if ($script:keptMetrics -ne $expected) { throw "Incorrect collector stop mode for $Reason" }
    }
}
& {
    $cleanup=([scriptblock]::Create($streamStart).Ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.TryStatementAst] -and $null -ne $_.Finally }).Finally.Extent.Text
    $cleanup=[scriptblock]::Create($cleanup.Substring(1,$cleanup.Length-2))
    $agentProcess=[pscustomobject]@{Id=62532;HasExited=$false}; $script:collectorStops=0
    function Stop-Process {param($Id,[switch]$Force) $script:collectorStops++}
    $KeepMetrics=$true; . $cleanup
    if ($script:collectorStops -ne 0) { throw 'A shared collector must survive stream exit.' }
    $KeepMetrics=$false; . $cleanup
    if ($script:collectorStops -ne 1) { throw 'Standalone stream cleanup must retain its original collector lifetime.' }
}

# A freshly launched child has one monotonic window to produce its first
# heartbeat.  If no heartbeat ever appears, take the circuit path directly
# instead of clearing the slots repeatedly through rapid ordinary retries.
$monotonicClockFunction = $restartAst.Find(
    {
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq "Get-TurzxMonotonicMilliseconds"
    },
    $true)
$startupWindowFunction = $restartAst.Find(
    {
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq "Set-TurzxChildHeartbeatStartupWindow"
    },
    $true)
if ($null -eq $monotonicClockFunction -or $null -eq $startupWindowFunction) {
    throw "Watchdog must define the monotonic startup-heartbeat deadline helpers."
}
& {
    # This script is exercised by both powershell.exe 5.1 and pwsh.exe 7.
    # Executing the real helper here prevents a PS7-only clock API from being
    # deployed into the Windows PowerShell scheduled-task owner again.
    . ([scriptblock]::Create($monotonicClockFunction.Extent.Text))
    $firstMonotonicMilliseconds = Get-TurzxMonotonicMilliseconds
    Start-Sleep -Milliseconds 2
    $secondMonotonicMilliseconds = Get-TurzxMonotonicMilliseconds
    if ($firstMonotonicMilliseconds -isnot [int64] -or
        $secondMonotonicMilliseconds -lt $firstMonotonicMilliseconds) {
        throw "Monotonic clock must execute and advance safely on the current PowerShell runtime."
    }
}

foreach ($pattern in @(
    '[switch]$HybridRefresh = $true',
    'scripts\start.ps1',
    'Get-ScheduledTask',
    'TURZX.SideScreen.Stream',
    'hybrid_diff_204_full_200',
    'period_ms',
    'repair-panel healthy'
)) {
    if ($fastRepair -notmatch [regex]::Escape($pattern)) {
        throw "Fast panel repair entrypoint missing exact 1 Hz recovery contract: $pattern"
    }
}
foreach ($pattern in @(
    '[int]$WaitSeconds = 120',
    'side-screen-watchdog.pid',
    'side-screen-stack-child.pid',
    'restart-on-start.flag',
    'StartSideScreenWatchdog-Hidden.vbs',
    '$liveWatchdogOwner',
    '$repairRequestedUtc',
    '$priorStackChildPid',
    '$postRepairStackOwner',
    '$restartRequestAcknowledged',
    '$utc.ToUniversalTime() -gt $repairRequestedUtc',
    'Requested in-place stack recycle from live watchdog',
    'HS2/display ownership preserved'
)) {
    if ($fastRepair -notmatch [regex]::Escape($pattern)) {
        throw "Fast panel repair must prefer the live watchdog owner without disturbing HS2: $pattern"
    }
}
$liveRecycleIndex = $fastRepair.IndexOf('if ($liveWatchdogOwner)', [StringComparison]::Ordinal)
$fullRestartIndex = $fastRepair.IndexOf('-File $startPath', [StringComparison]::OrdinalIgnoreCase)
if ($liveRecycleIndex -lt 0 -or $fullRestartIndex -le $liveRecycleIndex) {
    throw "Fast panel repair must try the in-place watchdog recycle before a full watchdog restart."
}
foreach ($pattern in @(
    'StopSideScreenStack.ps1',
    '-IncludeWatchdog',
    '-SkipStackEntrypoint',
    '-Quiet'
)) {
    if ($startEntry -notmatch [regex]::Escape($pattern)) {
        throw "Scheduled-task restart must reclaim an orphaned hidden watchdog before relaunch: $pattern"
    }
}
$taskEndIndex = $startEntry.IndexOf('schtasks.exe /End', [StringComparison]::OrdinalIgnoreCase)
$watchdogStopIndex = $startEntry.IndexOf('-IncludeWatchdog', [StringComparison]::OrdinalIgnoreCase)
$taskRunIndex = $startEntry.IndexOf('schtasks.exe /Run', [StringComparison]::OrdinalIgnoreCase)
if ($taskEndIndex -lt 0 -or $watchdogStopIndex -le $taskEndIndex -or $taskRunIndex -le $watchdogStopIndex) {
    throw "Scheduled-task restart ordering must be /End -> exact watchdog stop -> /Run."
}

$startTokens = $null
$startParseErrors = $null
$startAst = [System.Management.Automation.Language.Parser]::ParseFile(
    $startEntryPath,
    [ref]$startTokens,
    [ref]$startParseErrors)
if ($startParseErrors.Count -gt 0) {
    throw "Unable to parse scripts/start.ps1 for scheduled-task mode tests."
}
$taskModeFunction = $startAst.Find(
    {
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq "Test-ScheduledTaskActionMode"
    },
    $true)
if ($null -eq $taskModeFunction) {
    throw "scripts/start.ps1 must define Test-ScheduledTaskActionMode."
}
. ([scriptblock]::Create($taskModeFunction.Extent.Text))

$requestedModeFunction = $startAst.Find(
    {
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq "Resolve-RequestedSwitchMode"
    },
    $true)
if ($null -eq $requestedModeFunction) {
    throw "scripts/start.ps1 must preserve an explicitly installed task mode when the caller omits mode switches."
}
. ([scriptblock]::Create($requestedModeFunction.Extent.Text))

$requestedModeCases = @(
    @{ Name = "omitted Hybrid adopts registered Hybrid"; Arguments = '-HybridRefresh'; Flag = 'HybridRefresh'; Requested = $false; Explicit = $false; Expected = $true },
    @{ Name = "omitted Hybrid keeps registered full mode"; Arguments = '-Root "E:\repo"'; Flag = 'HybridRefresh'; Requested = $false; Explicit = $false; Expected = $false },
    @{ Name = "explicit false overrides registered Hybrid"; Arguments = '-HybridRefresh'; Flag = 'HybridRefresh'; Requested = $false; Explicit = $true; Expected = $false },
    @{ Name = "explicit true overrides registered full mode"; Arguments = '-Root "E:\repo"'; Flag = 'HybridRefresh'; Requested = $true; Explicit = $true; Expected = $true }
)
foreach ($case in $requestedModeCases) {
    $actual = Resolve-RequestedSwitchMode `
        -Arguments $case.Arguments `
        -FlagName $case.Flag `
        -RequestedValue $case.Requested `
        -WasExplicit $case.Explicit
    if ([bool]$actual -ne [bool]$case.Expected) {
        throw ("Requested task mode case failed: {0}; expected={1} actual={2}" -f $case.Name, $case.Expected, $actual)
    }
}

$modeCases = @(
    @{ Name = "full defaults match no flags"; Arguments = '-Root "E:\\repo"'; Hybrid = $false; Expected = $true },
    @{ Name = "hybrid flags match explicit request"; Arguments = '-HybridRefresh'; Hybrid = $true; Expected = $true },
    @{ Name = "old full task cannot satisfy hybrid request"; Arguments = '-Root "E:\\repo"'; Hybrid = $true; Expected = $false },
    @{ Name = "old hybrid task cannot satisfy full request"; Arguments = '-HybridRefresh'; Hybrid = $false; Expected = $false },
    @{ Name = "negative flags never impersonate positive mode"; Arguments = '-NoHybridRefresh'; Hybrid = $false; Expected = $true }
)
foreach ($case in $modeCases) {
    $actual = Test-ScheduledTaskActionMode `
        -Arguments $case.Arguments `
        -HybridRefreshEnabled $case.Hybrid
    if ([bool]$actual -ne [bool]$case.Expected) {
        throw ("Scheduled-task action mode case failed: {0}; expected={1} actual={2}" -f $case.Name, $case.Expected, $actual)
    }
}

foreach ($pattern in @(
    "WriteFileAtomically",
    "File.Replace",
    "SavePreviewAtomically",
    "TryQueuePreview",
    "TryReservePreviewWorker",
    "ProcessPriorityClass.AboveNormal",
    "ThreadPriority.AboveNormal",
    "WriteHeartbeatCopies",
    '"send_attempted"',
    '"send_ms"',
    '"full_resync_every_frames"',
    "stream-heartbeat-a.json",
    "stream-heartbeat-b.json",
    "preview warning:",
    "PreviewIntervalSeconds",
    "--preview-interval-seconds"
)) {
    if ($streamSource -notmatch [regex]::Escape($pattern)) {
        throw "Stream implementation missing reliability contract: $pattern"
    }
}

if ($streamSource -match [regex]::Escape("bitmap.Save(preview, ImageFormat.Png)")) {
    throw "Production preview must not overwrite stream-last.png directly on every frame."
}
if ($streamSource -match [regex]::Escape("File.WriteAllText(path, json.ToString(), Encoding.UTF8)")) {
    throw "Heartbeat must not overwrite stream-heartbeat.json in place."
}

$unverifiedDiffRejected = $false
try {
    & $streamStartPath -Root $Root -Diff -Frames 1 2>&1 | Out-Null
}
catch {
    if ($_.Exception.Message -match "differential command 204 is unverified") {
        $unverifiedDiffRejected = $true
    }
    else {
        throw
    }
}
if (-not $unverifiedDiffRejected) {
    throw "Live differential transport must fail closed before touching COM7."
}

foreach ($pattern in @(
    '[int]$PreviewIntervalSeconds = 45',
    '[string]$PreviewDir',
    '"--preview-interval-seconds"',
    '[int]$SendTimeoutMs = 10000',
    '"--send-timeout-ms"',
    '[string]$PythonPath',
    '"TURZX.SideScreen.Stream.*.exe"',
    '$staleBuildCutoff'
)) {
    if ($streamStart -notmatch [regex]::Escape($pattern)) {
        throw "StartVideoStream missing reliability contract: $pattern"
    }
}

$sendIndex = $streamSource.IndexOf("TurzxHelperSender.SendBitmap", [StringComparison]::Ordinal)
$previewIndex = $streamSource.IndexOf("TryQueuePreview", [StringComparison]::Ordinal)
if ($sendIndex -lt 0 -or $previewIndex -lt 0 -or $previewIndex -lt $sendIndex) {
    throw "Diagnostic preview must be queued only after the primary full-frame send path."
}

if ($stackStart -match '(?m)&\s+\$streamScript[^\r\n]*\s-Diff(?:\s|$)') {
    throw "Production stack must use the verified full-frame transport; differential command 204 remains experimental."
}
foreach ($pattern in @(
    '"-SendTimeoutMs", [string]$SendTimeoutMs',
    '"-MaxConsecutiveSendFailures", [string]$MaxConsecutiveSendFailures'
)) {
    if ($stackStart -notmatch [regex]::Escape($pattern)) {
        throw "Top-level stack delegation must preserve the configured recovery boundary: $pattern"
    }
}
if ($streamBackground -match 'if\s*\(\s*!\$NoDiff\s*\)') {
    throw "Background launcher must not enable differential command 204 by default."
}
$experimentalDiffGate = [regex]::Escape('if ($ExperimentalDiff -and !$NoDiff)') +
    '[\s\S]{0,200}' +
    [regex]::Escape('$arguments += @("-Diff", "-AllowUnverifiedDifferentialProtocol")')
if ($streamBackground -notmatch $experimentalDiffGate) {
    throw "Background differential command 204 must be gated by ExperimentalDiff and its explicit live opt-in."
}
if (([regex]::Matches($streamBackground, [regex]::Escape('"-Diff"'))).Count -ne 1) {
    throw "Background launcher must have exactly one differential argument insertion point."
}
foreach ($pattern in @('ExperimentalDiff', 'AllowUnverifiedDifferentialProtocol')) {
    if ($streamBackground -notmatch [regex]::Escape($pattern)) {
        throw "Background differential transport must remain explicitly experimental: $pattern"
    }
}
foreach ($pattern in @(
    'transport_mode',
    'verified_full_200',
    'AllowUnverifiedDifferentialProtocol'
)) {
    if ($streamSource -notmatch [regex]::Escape($pattern) -and
        $streamStart -notmatch [regex]::Escape($pattern)) {
        throw "Verified transport guard is missing: $pattern"
    }
}

foreach ($pattern in @(
    "[ValidateRange(1, 32)][int]`$LogBackupCount",
    "-PythonPath",
    "Write-BoundedLogLine",
    "MaxStackLogBytes",
    "MaxStreamLogBytes",
    "side-screen-stack.stdout.log"
)) {
    if ($stackStart -notmatch [regex]::Escape($pattern)) {
        throw "Stack Python selection missing dependency contract: $pattern"
    }
}

foreach ($pattern in @(
    "Write-BoundedLogLine",
    "MaxWatchdogLogBytes",
    "[ValidateRange(1, 32)][int]`$LogBackupCount",
    "BackupCount",
    '$frameStatus -ne "ok"'
)) {
    if ($watchdogStart -notmatch [regex]::Escape($pattern)) {
        throw "Watchdog log rotation missing bounded-log contract: $pattern"
    }
}
if ($watchdogStart -match [regex]::Escape("-RedirectStandardOutput `$stdoutPath")) {
    throw "Watchdog must not hold stdout open indefinitely; the worker must own bounded stdout logging."
}

if ($rendererTest -notmatch [regex]::Escape('outDir "tests\renderer-preview.png"')) {
    throw "Renderer test preview must stay under the isolated out\\tests directory."
}

foreach ($pattern in @(
    "psutil",
    "asyncpg",
    "Test-PythonModules"
)) {
    if ($runtimeCheck -notmatch [regex]::Escape($pattern)) {
        throw "Runtime checker missing Python dependency contract: $pattern"
    }
}

foreach ($pattern in @(
    "stream-heartbeat.json",
    "transport_mode",
    "verified_full_200",
    "Get-ScheduledTask",
    "Get-Process"
)) {
    if ($testEntry -notmatch [regex]::Escape($pattern)) {
        throw "Test entrypoint missing live-stream detection contract: $pattern"
    }
}
if ($testEntry -match [regex]::Escape('$_.CommandLine')) {
    throw "Live-stream detection must not depend on WMI CommandLine visibility."
}
if ($testEntry -match 'elseif\s*\(\s*\$runningStream\s*\)') {
    throw "The isolated dry-run video test must only be skipped when SkipStreamWhenRunning is explicit."
}

foreach ($pattern in @(
    "out\tests",
    "-PreviewDir",
    "finally",
    "Remove-Item"
)) {
    if ($videoTest -notmatch [regex]::Escape($pattern)) {
        throw "Video stream test must isolate production diagnostics; missing: $pattern"
    }
}

foreach ($pattern in @(
    "finally",
    "Remove-Item",
    "LastWriteTimeUtc",
    "TestStreamCadenceProgram.*"
)) {
    if ($cadenceTest -notmatch [regex]::Escape($pattern)) {
        throw "Cadence test must clean temporary build artifacts; missing: $pattern"
    }
}

$tokens = $null
$parseErrors = $null
$stackAst = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $side "StartSideScreenStack.ps1"),
    [ref]$tokens,
    [ref]$parseErrors)
if ($parseErrors.Count -gt 0) {
    throw "Unable to parse stack script for bounded-log behavior test."
}
$boundedFunction = $stackAst.Find(
    {
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq "Write-BoundedLogLine"
    },
    $true)
if ($null -eq $boundedFunction) {
    throw "Stack script must define Write-BoundedLogLine."
}

. ([scriptblock]::Create($boundedFunction.Extent.Text))

$watchdogTokens = $null
$watchdogParseErrors = $null
$watchdogAst = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $side "StartSideScreenWatchdog.ps1"),
    [ref]$watchdogTokens,
    [ref]$watchdogParseErrors)
if ($watchdogParseErrors.Count -gt 0) {
    throw "Unable to parse watchdog script for redundant-heartbeat behavior test."
}
$heartbeatFunction = $watchdogAst.Find(
    {
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq "Get-StreamHeartbeatHealth"
    },
    $true)
if ($null -eq $heartbeatFunction) {
    throw "Watchdog must define Get-StreamHeartbeatHealth."
}
. ([scriptblock]::Create($monotonicClockFunction.Extent.Text))
. ([scriptblock]::Create($heartbeatFunction.Extent.Text))

$snapshotDecisionFunction = $watchdogAst.Find(
    {
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq "Get-TurzxSnapshotStaleDecision"
    },
    $true)
if ($null -eq $snapshotDecisionFunction) {
    throw "Watchdog must define Get-TurzxSnapshotStaleDecision."
}
. ([scriptblock]::Create($snapshotDecisionFunction.Extent.Text))

$freshSnapshotDecision = Get-TurzxSnapshotStaleDecision `
    -SnapshotStatus "fresh" `
    -ConsecutiveFailures 4 `
    -Threshold 5
if ($freshSnapshotDecision.IsStale -or
    $freshSnapshotDecision.ConsecutiveFailures -ne 0) {
    throw "A fresh snapshot must clear the consecutive stale counter."
}
if ((Get-TurzxSnapshotStaleDecision -SnapshotStatus 'empty:TimeoutException' -ConsecutiveFailures 4 -Threshold 5).ConsecutiveFailures -ne 5) {
    throw 'Consecutive empty snapshots must remain available to the diagnostic log.'
}

& {
    $functions = $watchdogAst.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst]}, $true)
    . ([scriptblock]::Create(($functions | Where-Object Name -eq 'Invoke-TurzxMetricsRecovery').Extent.Text))
    . ([scriptblock]::Create(($functions | Where-Object Name -eq 'Stop-TurzxMetricsRecovery').Extent.Text))
    . ([scriptblock]::Create($startupWindowFunction.Extent.Text))
    $healthBody = $watchdogAst.FindAll({param($n) $n -is [Management.Automation.Language.IfStatementAst]}, $true) |
        Where-Object { $_.Clauses[0].Item1.Extent.Text -eq '$script:childHeartbeatObserved -or (Test-TurzxChildHeartbeatStartupDeadline)' }
    $healthStep = [scriptblock]::Create('$heartbeatHealth = Get-StreamHeartbeatHealth' + "`n" +
        '$heartbeatPending = $heartbeatHealth.PSObject.Properties["Pending"] -and $heartbeatHealth.Pending' + "`n" + $healthBody.Extent.Text)
    function Get-TurzxMonotonicMilliseconds { $script:metricsClockMs }
    function Get-TurzxMetricsEndpoint { param($ConfigPath) 'isolated metrics endpoint' }
    function Get-TurzxMetricsProgress { param($Endpoint) $script:collectorProgress }
    function Test-MetricsProcessActive { param($ProcessId) $script:collectorActive }
    function Test-TurzxMetricsSnapshotRecent { param($OutDir) $script:snapshotRecent }
    function Get-StreamHeartbeatHealth { [pscustomobject]@{Healthy=$frameHealthy; SnapshotStatus=$snapshotStatus; Reason='synthetic-frame'} }
    function Start-HiddenProcess {
        param($FilePath, $ArgumentList, $RedirectStandardOutput)
        if ($ArgumentList -notcontains '-RunTurzxMetricsRecoveryWorker') { throw 'Expected only the metrics worker.' }
        $script:maintenanceCalls++
        $worker = [pscustomobject]@{HasExited=$false; ExitCode=0}
        $worker | Add-Member ScriptMethod Dispose {}
        $worker | Add-Member ScriptMethod Kill { $this.HasExited = $true }
        $worker | Add-Member ScriptMethod WaitForExit { param($Milliseconds) $Milliseconds -le 1000 -and $this.HasExited }
        $worker
    }
    function Get-Content {param($LiteralPath, [switch]$Raw) $resultStatus}
    function Invoke-TurzxStackRestartAttempt {param($Reason, $DelaySeconds,[switch]$CheckFrameProgress) $script:stackRestarts++; [pscustomobject]@{Child=[pscustomobject]@{Id=42}} }
    $scriptDir='unused'; $outDir='unused'; $metricsRecoveryLogPath='unused.log'; $script:metricsRecoveryProcess=$null
    $script:metricsClockMs=0; $script:metricsNextProbeMs=0; $script:metricsHealthUnavailable=$null; $script:metricsLastProcessId=0
    $script:collectorActive=$true; $script:snapshotRecent=$true
    $script:collectorProgress=[pscustomobject]@{ProcessId=123; Sequence=1; AgeSeconds=31}
    $script:maintenanceCalls=0; $script:stackRestarts=0; $script:childHeartbeatObserved=$true
    $HeartbeatStartupGraceSeconds=60; $MaxConsecutiveSnapshotStaleHeartbeats=5; $MaxConsecutiveHeartbeatFailures=3; $MaxConsecutiveFailures=3
    $snapshotStaleHeartbeats=4; $consecutiveFailures=1; $snapshotStatus='stale:HttpRequestException'; $frameHealthy=$true
    foreach ($resultStatus in @('blocked remainingPids=123', 'started pid=456', 'started pid=789', 'started pid=987')) {
        $script:metricsLastAttemptUtc=[DateTime]::UtcNow.AddSeconds(-31)
        $heartbeatFailures=2
        . $healthStep
        if ($script:metricsRecoveryProcess -or $consecutiveFailures) { throw 'Stale renderer data must not start recovery or count as a frame failure.' }
        Invoke-TurzxMetricsRecovery -Probe
        $worker = $script:metricsRecoveryProcess
        if ($null -eq $worker -or $worker.HasExited) { throw 'The supervisor must finish the pass while maintenance is pending.' }
        $script:metricsLastAttemptUtc=[DateTime]::UtcNow.AddSeconds(-31)
        Invoke-TurzxMetricsRecovery -Probe
        if ($script:metricsRecoveryProcess -ne $worker) { throw 'Pending collector maintenance must not overlap.' }
        $worker.HasExited=$true
        Invoke-TurzxMetricsRecovery -Probe
        Invoke-TurzxMetricsRecovery -Probe
        if ($null -ne $script:metricsRecoveryProcess) { throw 'Cooldown must start when the worker finishes.' }
        $script:metricsClockMs += 5000
    }
    if ($script:maintenanceCalls -ne 4 -or $script:stackRestarts -ne 0 -or $heartbeatFailures -ne 0) { throw 'Collection stalls with verified frame progress must stay collector-only.' }
    foreach ($resultStatus in @('blocked maintenance-in-progress', 'skipped watchdog paused')) {
        $script:metricsLastAttemptUtc=[DateTime]::UtcNow.AddSeconds(-31)
        $script:metricsClockMs += 5000
        Invoke-TurzxMetricsRecovery -Probe
        $script:metricsRecoveryProcess.HasExited=$true
        Invoke-TurzxMetricsRecovery -Probe
        Invoke-TurzxMetricsRecovery
        if ($script:metricsRecoveryProcess) { throw 'No recovery may start while paused.' }
        $script:metricsClockMs += 2000
        Invoke-TurzxMetricsRecovery -Probe
        if (-not $script:metricsRecoveryProcess) { throw "Health must be checked again immediately after $resultStatus." }
        Stop-TurzxMetricsRecovery
    }
    $script:metricsClockMs += 5000
    Write-Host 'PASS next-poll collector check after maintenance or pause'
    $snapshotStatus='fresh'; . $healthStep
    if ($consecutiveFailures -ne 0 -or $snapshotStaleHeartbeats -ne 0) { throw 'A fresh snapshot must clear the stale sequence.' }
    $script:metricsLastAttemptUtc=[DateTime]::UtcNow.AddSeconds(-31)
    $script:collectorProgress.AgeSeconds=1
    Invoke-TurzxMetricsRecovery -Probe
    $script:metricsClockMs += 5000
    $script:collectorProgress=$null
    Invoke-TurzxMetricsRecovery -Probe
    if ($script:metricsRecoveryProcess) { throw 'Transient health unavailability must not launch recovery.' }
    $script:metricsClockMs += 31000
    Invoke-TurzxMetricsRecovery -Probe
    if ($script:metricsRecoveryProcess) { throw 'A freshly published file proves progress while health is unavailable.' }
    $script:collectorActive=$false; $script:metricsClockMs += 5000
    Invoke-TurzxMetricsRecovery
    if ($script:metricsRecoveryProcess) { throw 'A paused watchdog must not launch recovery.' }
    Invoke-TurzxMetricsRecovery -Probe
    $frameHealthy=$false; $heartbeatFailures=2; . $healthStep
    if ($script:stackRestarts -ne 1 -or $null -eq $script:metricsRecoveryProcess) { throw 'Pending collector maintenance must not suppress genuine frame recovery.' }
    Stop-TurzxMetricsRecovery
    if ($null -ne $script:metricsRecoveryProcess) { throw 'An explicit stop must retire the exact metrics worker before clearing it.' }
    function Get-StreamHeartbeatHealth { [pscustomobject]@{Healthy=$false; Pending=$true; Reason='sharing-conflict'} }
    $script:childHeartbeatObserved=$true
    $heartbeatFailures=2
    foreach($read in 1..3){ . $healthStep; throw 'A pending read must skip unhealthy counting for this pass.' }
    if($heartbeatFailures -ne 0 -or $script:stackRestarts -ne 1){throw 'Deferred reads must not accumulate a full-stack restart.'}

}

$heartbeatTestRoot = Join-Path ([IO.Path]::GetTempPath()) ("turzx-heartbeat-slots-{0}" -f [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $heartbeatTestRoot | Out-Null
$legacyHeartbeat = Join-Path $heartbeatTestRoot "stream-heartbeat.json"
$slotAHeartbeat = Join-Path $heartbeatTestRoot "stream-heartbeat-a.json"
$slotBHeartbeat = Join-Path $heartbeatTestRoot "stream-heartbeat-b.json"
$heartbeatPaths = @($legacyHeartbeat, $slotAHeartbeat, $slotBHeartbeat)
$HeartbeatStaleSeconds = 15
$script:streamHeartbeatFrame = 0; $script:streamHeartbeatProgressMs = 0L
$script:heartbeatWarnings=@()
function Write-WatchdogLog { param([string]$Message) $script:heartbeatWarnings += $Message }
$HeartbeatMaxSendMs = 10000
$HeartbeatMaxElapsedMs = 12000
$HeartbeatMaxPeriodMs = 15000
$DiffSendTimeoutMs = 900
$FullResyncEveryFrames = 900
$HybridRefresh = $false
$Port = 'COM7'; $script:turzxStackStartedUtc = [DateTime]::MinValue
function Set-HeartbeatFixture {
    param($LiteralPath, $Value, $Encoding)
    $record = $Value | ConvertFrom-Json
    $record | Add-Member NoteProperty port $Port
    $record | Add-Member NoteProperty utc ([DateTime]::UtcNow.ToString('o'))
    # Write and close one stream before the next deliberate sharing-conflict check.
    [IO.File]::WriteAllText($LiteralPath, ($record | ConvertTo-Json -Compress), [Text.Encoding]::$Encoding)
}
try {
    Set-HeartbeatFixture -LiteralPath $slotBHeartbeat -Value '{"frame":41,"status":"ok","error":null,"transport_mode":"verified_full_200","send_attempted":true,"send_ms":2300,"elapsed_ms":2400,"period_ms":3000}' -Encoding UTF8
    (Get-Item -LiteralPath $slotBHeartbeat).LastWriteTimeUtc = [DateTime]::UtcNow.AddSeconds(-1)
    Set-HeartbeatFixture -LiteralPath $legacyHeartbeat -Value '{"frame":40,"status":"ok","error":null,"transport_mode":"verified_full_200"}' -Encoding UTF8
    (Get-Item -LiteralPath $legacyHeartbeat).LastWriteTimeUtc = [DateTime]::UtcNow

    $legacyLock = [IO.File]::Open(
        $legacyHeartbeat,
        [IO.FileMode]::Open,
        [IO.FileAccess]::Read,
        [IO.FileShare]::None)
    try {
        $slotHealth = Get-StreamHeartbeatHealth
    }
    finally {
        $legacyLock.Dispose()
    }
    if (-not $slotHealth.Healthy -or $slotHealth.Reason -notmatch "stream-heartbeat-b.json") {
        throw "Watchdog did not recover from a locked legacy heartbeat via the alternate slot: $($slotHealth.Reason)"
    }
    # A live publisher may retain write access while allowing a shared reader.
    $publisherHandle = [IO.File]::Open($slotBHeartbeat, [IO.FileMode]::Open,
        [IO.FileAccess]::ReadWrite, ([IO.FileShare]::Read -bor [IO.FileShare]::Delete))
    try {
        $sharedHealth = Get-StreamHeartbeatHealth
        if (-not $sharedHealth.Healthy) { throw "Shared heartbeat read failed: $($sharedHealth.Reason)" }
    }
    finally { $publisherHandle.Dispose() }
    $exclusiveHandle = [IO.File]::Open($slotBHeartbeat, [IO.FileMode]::Open,
        [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    $exclusiveHandle.Dispose()
    if ($heartbeatFunction.Extent.Text -notmatch '\[IO\.FileShare\]::ReadWrite\s+-bor\s+\[IO\.FileShare\]::Delete') {
        throw "Heartbeat readers must permit atomic replacement while reading."
    }
    Set-HeartbeatFixture -LiteralPath $slotBHeartbeat -Value '{"frame":41,"status":"ok","snapshot_status":"stale:TimeoutException","error":null,"transport_mode":"verified_full_200","send_attempted":true,"send_ms":40,"elapsed_ms":80,"period_ms":3000}' -Encoding UTF8
    (Get-Item -LiteralPath $slotBHeartbeat).LastWriteTimeUtc = [DateTime]::UtcNow
    $staleSnapshotHealth = Get-StreamHeartbeatHealth
    if (-not $staleSnapshotHealth.Healthy -or
        $staleSnapshotHealth.SnapshotStatus -ne "stale:TimeoutException") {
        throw "Watchdog must expose a stale snapshot status for the bounded decision layer."
    }
    # Keep subsequent fixtures deterministic even on filesystems whose write-time
    # resolution makes two immediate writes compare equal.
    (Get-Item -LiteralPath $legacyHeartbeat).LastWriteTimeUtc = [DateTime]::UtcNow.AddSeconds(-5)

    Set-HeartbeatFixture -LiteralPath $slotBHeartbeat -Value '{"frame":42,"status":"ok","error":null,"transport_mode":"verified_full_200","send_attempted":false,"send_ms":0,"elapsed_ms":20,"period_ms":3000}' -Encoding UTF8
    (Get-Item -LiteralPath $slotBHeartbeat).LastWriteTimeUtc = [DateTime]::UtcNow
    $noSendHealth = Get-StreamHeartbeatHealth
    if ($noSendHealth.Healthy -or $noSendHealth.Reason -notmatch "send-not-attempted") {
        throw "Watchdog must not accept a dry-run heartbeat that never wrote to COM7."
    }

    Set-HeartbeatFixture -LiteralPath $slotBHeartbeat -Value '{"frame":42,"status":"ok","error":null,"transport_mode":"verified_full_200","send_attempted":true,"send_ms":-1,"elapsed_ms":2400,"period_ms":3000}' -Encoding UTF8
    (Get-Item -LiteralPath $slotBHeartbeat).LastWriteTimeUtc = [DateTime]::UtcNow
    $negativeTimingHealth = Get-StreamHeartbeatHealth
    if ($negativeTimingHealth.Healthy -or $negativeTimingHealth.Reason -notmatch "timing-invalid") {
        throw "Watchdog must reject negative timing values instead of bypassing upper bounds."
    }

    Set-HeartbeatFixture -LiteralPath $slotBHeartbeat -Value '{"frame":42,"status":"ok","error":null,"transport_mode":"experimental_diff_204"}' -Encoding UTF8
    (Get-Item -LiteralPath $slotBHeartbeat).LastWriteTimeUtc = [DateTime]::UtcNow
    $experimentalHealth = Get-StreamHeartbeatHealth
    if ($experimentalHealth.Healthy -or $experimentalHealth.Reason -notmatch "transport-unverified") {
        throw "Watchdog must reject an experimental differential transport heartbeat."
    }

    Set-HeartbeatFixture -LiteralPath $slotBHeartbeat -Value '{"frame":43,"status":"ok","error":null,"transport_mode":"hybrid_diff_204_full_200","frame_transport":"diff_204","last_full_frame":1,"full_resync_every_frames":900,"send_attempted":true,"send_ms":40,"elapsed_ms":80,"period_ms":1000}' -Encoding UTF8
    (Get-Item -LiteralPath $slotBHeartbeat).LastWriteTimeUtc = [DateTime]::UtcNow
    $hybridDisabledHealth = Get-StreamHeartbeatHealth
    if ($hybridDisabledHealth.Healthy -or $hybridDisabledHealth.Reason -notmatch "transport-unverified") {
        throw "Watchdog must reject a hybrid heartbeat unless HybridRefresh was explicitly enabled."
    }

    $HybridRefresh = $true
    $hybridEnabledHealth = Get-StreamHeartbeatHealth
    if (-not $hybridEnabledHealth.Healthy) {
        throw "Watchdog must accept a valid hybrid heartbeat when HybridRefresh is explicit: $($hybridEnabledHealth.Reason)"
    }

    Set-HeartbeatFixture -LiteralPath $slotBHeartbeat -Value '{"frame":44,"status":"ok","error":null,"transport_mode":"hybrid_diff_204_full_200","frame_transport":"diff_204","last_full_frame":1,"full_resync_every_frames":900,"send_attempted":true,"send_ms":901,"elapsed_ms":940,"period_ms":1000}' -Encoding UTF8
    (Get-Item -LiteralPath $slotBHeartbeat).LastWriteTimeUtc = [DateTime]::UtcNow
    $hybridDiffOverrunHealth = Get-StreamHeartbeatHealth
    if (-not $hybridDiffOverrunHealth.Healthy -or -not ($script:heartbeatWarnings -match "send-overrun sendMs=901 limitMs=900")) {
        throw "The dedicated diff budget must warn while a completed advancing frame remains healthy."
    }

    Set-HeartbeatFixture -LiteralPath $slotBHeartbeat -Value '{"frame":45,"status":"ok","error":null,"transport_mode":"hybrid_diff_204_full_200","frame_transport":"full_200","last_full_frame":45,"full_resync_every_frames":900,"send_attempted":true,"send_ms":4600,"elapsed_ms":4800,"period_ms":5000}' -Encoding UTF8
    (Get-Item -LiteralPath $slotBHeartbeat).LastWriteTimeUtc = [DateTime]::UtcNow
    $hybridBaselineHealth = Get-StreamHeartbeatHealth
    if (-not $hybridBaselineHealth.Healthy) {
        throw "Watchdog must allow a bounded hybrid startup/recovery command-200 baseline: $($hybridBaselineHealth.Reason)"
    }

    Set-HeartbeatFixture -LiteralPath $slotBHeartbeat -Value '{"frame":1800,"status":"ok","error":null,"transport_mode":"hybrid_diff_204_full_200","frame_transport":"diff_204","last_full_frame":900,"full_resync_every_frames":900,"send_attempted":true,"send_ms":40,"elapsed_ms":80,"period_ms":1000}' -Encoding UTF8
    (Get-Item -LiteralPath $slotBHeartbeat).LastWriteTimeUtc = [DateTime]::UtcNow
    $hybridResyncOverdueHealth = Get-StreamHeartbeatHealth
    if ($hybridResyncOverdueHealth.Healthy -or $hybridResyncOverdueHealth.Reason -notmatch "full-resync-overdue") {
        throw "Watchdog must restart a hybrid stream that silently stopped producing full recovery frames."
    }

    Set-HeartbeatFixture -LiteralPath $slotBHeartbeat -Value '{"frame":46,"status":"ok","error":null,"transport_mode":"hybrid_diff_204_full_200","frame_transport":"diff_204","last_full_frame":45,"full_resync_every_frames":0,"send_attempted":true,"send_ms":40,"elapsed_ms":80,"period_ms":1000}' -Encoding UTF8
    (Get-Item -LiteralPath $slotBHeartbeat).LastWriteTimeUtc = [DateTime]::UtcNow
    $hybridResyncDisabledHealth = Get-StreamHeartbeatHealth
    if ($hybridResyncDisabledHealth.Healthy -or $hybridResyncDisabledHealth.Reason -notmatch "full-resync-config-mismatch") {
        throw "Watchdog must reject a hybrid worker that silently disabled periodic panel recovery."
    }
    $HybridRefresh = $false

    Set-HeartbeatFixture -LiteralPath $slotBHeartbeat -Value '{"frame":43,"status":"ok","error":null,"transport_mode":"verified_full_200","send_attempted":true,"send_ms":10001,"elapsed_ms":10100,"period_ms":3000}' -Encoding UTF8
    (Get-Item -LiteralPath $slotBHeartbeat).LastWriteTimeUtc = [DateTime]::UtcNow
    $slowSendHealth = Get-StreamHeartbeatHealth
    if (-not $slowSendHealth.Healthy) {
        throw "A completed successful send overrun must not restart a progressing stream."
    }

    Set-HeartbeatFixture -LiteralPath $slotBHeartbeat -Value '{"frame":44,"status":"ok","error":null,"transport_mode":"verified_full_200","send_attempted":true,"send_ms":2300,"elapsed_ms":12001,"period_ms":15001}' -Encoding UTF8
    (Get-Item -LiteralPath $slotBHeartbeat).LastWriteTimeUtc = [DateTime]::UtcNow
    $slowFrameHealth = Get-StreamHeartbeatHealth
    if (-not $slowFrameHealth.Healthy) {
        throw "A published successful frame after starvation has already resumed."
    }

    # Replay 18:23: all slots unreadable, frame2699 resumes after 19.363s,
    # the same heartbeat stays visible during a six-second full send, then 2701.
    $script:streamHeartbeatFrame=2698; $script:streamHeartbeatProgressMs=Get-TurzxMonotonicMilliseconds
    $holders=@()
    foreach($path in $heartbeatPaths){if(-not (Test-Path $path)){Set-Content $path -Value "{}" -Encoding UTF8}}
    try {
        foreach($path in $heartbeatPaths){$holders += [IO.File]::Open($path,[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)}
        $busy=Get-StreamHeartbeatHealth
        if (-not $busy.Pending) { throw 'Brief read conflict must defer, not claim a stuck stream.' }
        $holders[0].Dispose();Set-Content $heartbeatPaths[0] -Value '{broken' -Encoding UTF8
        $mixed=Get-StreamHeartbeatHealth
        if($mixed.Healthy -or $mixed.PSObject.Properties['Pending']){throw 'A sharing conflict must not mask a separate malformed JSON slot.'}
        $holders[0]=[IO.File]::Open($heartbeatPaths[0],[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)

        $script:streamHeartbeatProgressMs -= 16000
        $expired=Get-StreamHeartbeatHealth
        if ($expired.Healthy -or $expired.PSObject.Properties['Pending']) { throw 'Read conflicts cannot renew the no-progress deadline.' }
    } finally {foreach($holder in $holders){$holder.Dispose()}}
    $healthyFrame=@{frame=2699;status='ok';error=$null;port=$Port;utc=[DateTime]::UtcNow.ToString('o');transport_mode='verified_full_200';send_attempted=$true;send_ms=5;elapsed_ms=1743;period_ms=19363}
    $healthyFrame|ConvertTo-Json|Set-Content $slotBHeartbeat -Encoding UTF8
    if (-not (Get-StreamHeartbeatHealth).Healthy) { throw 'Frame2699 proves progress after the stall.' }
    $script:streamHeartbeatProgressMs -= 6000
    if (-not (Get-StreamHeartbeatHealth).Healthy) { throw 'An in-flight six-second full frame must not amplify the old overrun.' }
    $healthyFrame.frame=2701;$healthyFrame.period_ms=1000
    $healthyFrame|ConvertTo-Json|Set-Content $slotBHeartbeat -Encoding UTF8
    if (-not (Get-StreamHeartbeatHealth).Healthy) { throw 'Frame2701 must clear the earlier stall.' }
    $script:streamHeartbeatProgressMs -= 16000
    $healthyFrame|ConvertTo-Json|Set-Content $slotBHeartbeat -Encoding UTF8
    $frozen=Get-StreamHeartbeatHealth
    if ($frozen.Healthy -or $frozen.Reason -notmatch 'frame-not-advancing') { throw 'A freshly rewritten but unchanged frame must still restart.' }
    $healthyFrame.status='fatal'
    $healthyFrame|ConvertTo-Json|Set-Content $slotBHeartbeat -Encoding UTF8
    if ((Get-StreamHeartbeatHealth).Reason -notmatch 'frame-status=fatal') { throw 'Progress grace must never hide a fatal heartbeat.' }
}
finally {
    Remove-Item -LiteralPath $heartbeatTestRoot -Recurse -Force -ErrorAction SilentlyContinue
}

$rotationRoot = Join-Path ([IO.Path]::GetTempPath()) ("turzx-log-rotation-{0}" -f [guid]::NewGuid().ToString("N"))
$rotationPath = Join-Path $rotationRoot "bounded.log"
New-Item -ItemType Directory -Force -Path $rotationRoot | Out-Null
try {
    1..80 | ForEach-Object {
        Write-BoundedLogLine -Path $rotationPath -Message (("{0:D3} " -f $_) + ("x" * 120)) -MaxBytes 1024 -BackupCount 2
    }
    $rotationFiles = @(Get-ChildItem -LiteralPath $rotationRoot -File)
    if ($rotationFiles.Count -gt 3) {
        throw "Bounded log retained too many files: $($rotationFiles.Count)"
    }
    if (!(Test-Path -LiteralPath ($rotationPath + ".1"))) {
        throw "Bounded log did not create a rotated backup."
    }
    if (($rotationFiles | Measure-Object Length -Maximum).Maximum -gt 1200) {
        throw "Bounded log exceeded configured size by more than one record."
    }

    $oversizedPath = Join-Path $rotationRoot "oversized.log"
    Set-Content -LiteralPath $oversizedPath -Value ("z" * 4096) -Encoding UTF8
    Write-BoundedLogLine -Path $oversizedPath -Message "fresh bounded record" -MaxBytes 1024 -BackupCount 2
    $oversizedFiles = @(Get-ChildItem -LiteralPath $rotationRoot -File -Filter "oversized.log*")
    if (($oversizedFiles | Measure-Object Length -Maximum).Maximum -gt 1200) {
        throw "Pre-existing oversized log was retained above the configured bound."
    }

    $lockedPath = Join-Path $rotationRoot "locked.log"
    Set-Content -LiteralPath $lockedPath -Value ("y" * 128) -Encoding UTF8
    $lockedStream = [IO.File]::Open(
        $lockedPath,
        [IO.FileMode]::Open,
        [IO.FileAccess]::Read,
        [IO.FileShare]::None)
    try {
        Write-BoundedLogLine -Path $lockedPath -Message "diagnostic write must not stop the worker" -MaxBytes 64 -BackupCount 2
    }
    finally {
        $lockedStream.Dispose()
    }
}
finally {
    Remove-Item -LiteralPath $rotationRoot -Recurse -Force -ErrorAction SilentlyContinue
}

# Replay startup cleanup with a same-name foreign script taking our path as an argument.
$identityAst = [scriptblock]::Create((Get-Content -Raw -LiteralPath (Join-Path $side 'MetricsEndpointPolicy.ps1'))).Ast
$parentDefinition = $identityAst.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Test-OwnedStreamParent'}, $true)
$duplicateCleanup = $restartAst.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Stop-OtherWatchdogs'}, $true)
& {
    $scriptDir = $side; $StopProcessSnapshotTimeoutSeconds = 7
    . ([scriptblock]::Create($parentDefinition.Extent.Text))
    . ([scriptblock]::Create($duplicateCleanup.Extent.Text))
    $owned = [pscustomobject]@{ProcessId=62532;Name='powershell.exe';CommandLine=('powershell.exe -NoProfile -ExecutionPolicy Bypass -File "{0}\StartSideScreenWatchdog.ps1"' -f $side)}
    $foreign = [pscustomobject]@{ProcessId=62533;Name='powershell.exe';CommandLine=''}
    function Get-CimInstance { [CmdletBinding()]param($ClassName,$Filter,$Property,$OperationTimeoutSec) $owned; $foreign }
    function Get-SnapshotProcess { param($Candidate) $script:startupStopIds += $Candidate.ProcessId }
    function Stop-Process { [CmdletBinding()]param($Id,[switch]$Force) $script:startupStopIds += $Id }
    function Start-Sleep { param($Milliseconds) }
    function Write-WatchdogLog { param($Message) }
    foreach ($mode in @('-File', '-f', '-Command', '')) {
        $foreign.CommandLine = 'powershell.exe {0} E:\Other\StartSideScreenWatchdog.ps1 -File "{1}\StartSideScreenWatchdog.ps1"' -f $mode,$side
        $script:startupStopIds = @()
        Stop-OtherWatchdogs -Reason 'synthetic-start'
        if (($script:startupStopIds -join ',') -ne '62532') { throw 'Startup cleanup must target only the exact project entrypoint.' }
    }
}
if ($stopSourceText -match 'taskkill\.exe[^\r\n]*(?:/IM\b|/T\b)') {
    throw 'Machine-wide and descendant tree kills are forbidden for the panel stop path.'
}
Write-Host "Runtime reliability checks completed."
