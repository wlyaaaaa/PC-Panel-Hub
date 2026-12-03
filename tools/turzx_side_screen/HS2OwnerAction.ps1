[CmdletBinding()]
param([string]$SyncStatePath, [string]$CockpitRoot = 'E:\PCConfig', [switch]$SkipGitSync)

$script:hs2OwnerActionScript = $PSCommandPath
$script:hs2OwnerActionState = $null
$script:hs2OwnerActionWorker = $null
$script:hs2OwnerActionSynced = ''
$script:hs2OwnerActionNextAttempt = [DateTimeOffset]::MinValue

function Test-HS2OverlayRefreshed([string]$Path, [DateTimeOffset]$After, [DateTimeOffset]$Now) {
    try {
        $snapshot = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
        $at = [DateTimeOffset]$snapshot.at
        return $snapshot.v -eq 1 -and $at -gt $After -and $at -ge $Now.AddSeconds(-5) -and $at -le $Now
    } catch { return $false }
}

function Publish-HS2OwnerActionState(
    [string]$Path, [ValidateSet('code10','boot-rom','native-recovered','recovered')][string]$State,
    [string]$OverlaySnapshot, $OverlayProcess
) {
    try {
        if ($null -eq $script:hs2OwnerActionState) {
            if (Test-Path -LiteralPath $Path) {
                $script:hs2OwnerActionState = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
            } else { $script:hs2OwnerActionState = [pscustomobject]@{state=''; at=''; episode=''} }
        }
        $now = [DateTimeOffset]::UtcNow
        $previous = $script:hs2OwnerActionState
        if ($State -ceq 'native-recovered' -and $previous.state -cnotin @('code10','boot-rom','native-recovered')) { return }
        if ($State -ceq 'recovered' -and $previous.state -cne 'recovered') {
            if (-not $previous.state) { return }
            $faultAt = [DateTimeOffset]$previous.at
            $startedAt = [DateTimeOffset]$OverlayProcess.StartTime
            $after = if ($faultAt -gt $startedAt) { $faultAt } else { $startedAt }
            if (-not (Test-HS2OverlayRefreshed $OverlaySnapshot $after $now)) { return }
        }
        if ($previous.state -cne $State) {
            $episode = if ($previous.state -cin @('code10','boot-rom') -or
                ($previous.state -ceq 'native-recovered' -and $State -ceq 'recovered')) {
                ([DateTimeOffset]$previous.episode).ToUniversalTime().ToString('o')
            } else { $now.ToString('o') }
            $next = [pscustomobject]@{state=$State; at=$now.ToString('o'); episode=$episode}
            $temporary = "$Path.$PID.tmp"
            [IO.File]::WriteAllText($temporary, ($next | ConvertTo-Json -Compress))
            if (Test-Path -LiteralPath $Path) { [IO.File]::Replace($temporary, $Path, [NullString]::Value) }
            else { [IO.File]::Move($temporary, $Path) }
            $script:hs2OwnerActionState = $next
            $script:hs2OwnerActionNextAttempt = $now
        }
        if ($script:hs2OwnerActionWorker) {
            $worker = $script:hs2OwnerActionWorker
            if (-not $worker.Process.HasExited) { return }
            if ($worker.Process.ExitCode -eq 0) { $script:hs2OwnerActionSynced = $worker.At }
            $worker.Process.Dispose()
            $script:hs2OwnerActionWorker = $null
        }
        $at = $script:hs2OwnerActionState.at
        if ($at -ceq $script:hs2OwnerActionSynced -or $now -lt $script:hs2OwnerActionNextAttempt) { return }
        $script:hs2OwnerActionNextAttempt = $now.AddMinutes(1)
        $arguments = @('-NoProfile','-NonInteractive','-File',$script:hs2OwnerActionScript,'-SyncStatePath',$Path)
        $pwsh = (Get-Command pwsh.exe -CommandType Application | Select-Object -First 1).Source
        $process = Start-HiddenProcess -FilePath $pwsh -ArgumentList $arguments `
            -RedirectStandardError ([IO.Path]::ChangeExtension($Path, '.stderr.log'))
        $script:hs2OwnerActionWorker = @{Process=$process; At=$at}
    } catch { Write-Warning "HS2 owner action: $($_.Exception.Message)" }
}

function Sync-HS2OwnerAction([string]$Path, [string]$Root, [switch]$SkipGitSync) {
    $receipt = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable -DateKind String
    $result = switch -CaseSensitive ($receipt.state) {
        'code10' { 'bounded-recovery-not-verified' }
        'boot-rom' { 'read-only-wait' }
        'native-recovered' { 'native-controller-verified' }
        'recovered' { 'windows-display-and-overlay-verified' }
    }
    if (-not $result) { return }
    $key = 'source:pc-panel-hub:hs2'
    $candidate = @{
        candidate_id=$key; issue_key=$key; project='pc-panel-hub'; visibility='owner'; owner_condition=$true
        reason=if ($receipt.state -cin @('native-recovered','recovered')) { 'recovered' } else { 'needs_owner' }
        evidence_ref=$Path; observed_at=$receipt.at
        facts=@{title='水冷屏状态'; state=$receipt.state; result=$result; episode=$receipt.episode}
    }
    & (Join-Path $Root 'tools/Submit-OwnerReviewCandidate.ps1') -CandidateJson ($candidate | ConvertTo-Json -Compress) -RepoRoot $Root

    # Legacy reminders were keyed per episode and required the Windows overlay.
    if ($receipt.state -cne 'recovered') { return }
    $registry = Get-Content -LiteralPath (Join-Path $Root 'registries/pending_acceptance.json') -Raw | ConvertFrom-Json -AsHashtable
    $active = $registry.items | Where-Object { $_.source -ceq 'pc-panel-hub-hs2-power-cycle' -and $_.status -cin @('pending','on_hold','failed') } | Select-Object -First 1
    if ($active) {
        $note = '已确认水冷屏重新进入 Windows 显示模式，浮层已刷新。'
        $closed = @{at=$receipt.at; kind='ai_closed'; text=$note} | ConvertTo-Json -Compress
        & (Join-Path $Root 'tools/Set-OwnerItem.ps1') -Mode Close -Id $active.id -Result passed -Note $note -ClosedJson $closed -RepoRoot $Root -SkipGitSync:$SkipGitSync
    }
}

if ($SyncStatePath) {
    $ErrorActionPreference = 'Stop'
    Sync-HS2OwnerAction $SyncStatePath $CockpitRoot -SkipGitSync:$SkipGitSync | ConvertTo-Json -Depth 8 -Compress
}
