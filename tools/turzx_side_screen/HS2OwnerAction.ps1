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
    [string]$Path, [ValidateSet('code10','boot-rom','recovered')][string]$State,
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
        if ($State -ceq 'recovered' -and $previous.state -cne 'recovered') {
            if (-not $previous.state) { return }
            $faultAt = [DateTimeOffset]$previous.at
            $startedAt = [DateTimeOffset]$OverlayProcess.StartTime
            $after = if ($faultAt -gt $startedAt) { $faultAt } else { $startedAt }
            if (-not (Test-HS2OverlayRefreshed $OverlaySnapshot $after $now)) { return }
        }
        if ($previous.state -cne $State) {
            $episode = if ($previous.state -cin @('code10','boot-rom')) {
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
    $source = 'pc-panel-hub-hs2-power-cycle'
    $episode = ([DateTimeOffset]$receipt.episode).UtcDateTime.ToString('yyyyMMddHHmmssfffffff')
    $id = "$source-$episode"
    $registry = Get-Content -LiteralPath (Join-Path $Root 'registries/pending_acceptance.json') -Raw | ConvertFrom-Json -AsHashtable
    $active = $registry.items | Where-Object { $_.source -ceq $source -and $_.status -cin @('pending','on_hold','failed') } | Select-Object -First 1
    $writer = Join-Path $Root 'tools/Set-OwnerItem.ps1'
    if ($receipt.state -ceq 'recovered') {
        if ($active) {
            $note = '已确认水冷屏重新进入 Windows 显示模式，浮层已刷新。'
            $closed = @{at=$receipt.at; kind='ai_closed'; text=$note} | ConvertTo-Json -Compress
            & $writer -Mode Close -Id $active.id -Result passed -Note $note -ClosedJson $closed -RepoRoot $Root -SkipGitSync:$SkipGitSync
        }
        return
    }
    if ($receipt.state -cnotin @('code10','boot-rom') -or $active -or ($registry.items | Where-Object id -CEQ $id)) { return }

    $criteria = 'Windows 重新识别水冷屏，屏上的浮层恢复刷新。'
    $fields = @{
        Mode='Add'; Id=$id; Source=$source; IssueKey="pc-panel-hub:hs2-$episode"
        RepoRoot=$Root; SkipGitSync=$SkipGitSync; WebsiteProject='wlyaaaaa/PC-Panel-Hub'; Project='pc-panel-hub'
        Who='user'; AskKind='action'; OwnerKind='do'; Mobile='in_person'; RequiresInPerson=$true; Minutes=5
        Sentence='水冷屏没启动，请把电脑完全断电后重开'; PublicTitle='水冷屏需要检查'
        NowReason=if ($receipt.state -ceq 'code10') { 'Windows 检测到水冷屏无法启动。' } else { '水冷屏停在引导模式，Windows 还无法使用它。' }
        WhyYou='完全断电和检查机箱里的接线需要你在电脑旁操作。'
        Steps=@('完全关机，关掉电源开关或拔掉电源线，等约 30 秒后再通电开机。',
                '如果水冷屏还是没启动，再关机断电，打开机箱检查主板上接水冷屏的 9 针 2.0 接口、线缆两端和水冷屏扁平的辅助电源插头是否插牢。')
        Consequence='水冷屏上的时钟和通知暂时看不到。'; DoneWhen=$criteria; PassCriteria=$criteria
        AiHint='看门狗确认 Windows 上的水冷屏和浮层都恢复后自动关闭。机箱内检查的是 USB 2.0 排针、线缆两端和 SATA 辅助供电。'
        Topic=$source; OccurrenceAt=$receipt.episode
    }
    & $writer @fields
}

if ($SyncStatePath) {
    $ErrorActionPreference = 'Stop'
    Sync-HS2OwnerAction $SyncStatePath $CockpitRoot -SkipGitSync:$SkipGitSync | ConvertTo-Json -Depth 8 -Compress
}
