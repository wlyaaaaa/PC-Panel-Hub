Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
function Add-Type { throw 'Policy loading must not compile code' }
try {
 . (Join-Path (Split-Path $PSScriptRoot -Parent) 'tools\turzx_side_screen\MetricsEndpointPolicy.ps1')
} finally { Remove-Item -LiteralPath Function:\Add-Type }
if(-not(Test-MetricsProcessActive -ProcessId $PID)){throw 'Current real process must be alive'}
$startInfo=[Diagnostics.ProcessStartInfo]::new((Join-Path $env:SystemRoot 'System32\cmd.exe'))
$startInfo.UseShellExecute=$false
$startInfo.CreateNoWindow=$true
$startInfo.WindowStyle=[Diagnostics.ProcessWindowStyle]::Hidden
$startInfo.Arguments='/d /c exit 259'
$child=[Diagnostics.Process]::Start($startInfo)
try {
 $heldHandle=$child.Handle # Keep the completed process registered while checking its completion.
 if(-not$child.WaitForExit(10000)){throw 'Exit-259 child did not complete in time'}
 if($child.ExitCode-ne259){throw 'Exit-259 child returned an unexpected exit code'}
 if(Test-MetricsProcessActive -ProcessId $child.Id){throw 'A completed process with exit code 259 must be inactive'}
} finally {
 if(-not$child.HasExited){$child.Kill();$child.WaitForExit()}
 $child.Dispose()
}
& {
 function Get-NetTCPConnection { throw 'provider unavailable' }
 $listener=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
 try {
  $listener.Start()
  $port=$listener.LocalEndpoint.Port
  if(Test-MetricsEndpointBind -Port $port){throw 'An active loopback listener must block reuse'}
  $listener.Stop()
  if(-not(Test-MetricsEndpointBind -Port $port)){throw 'A released loopback endpoint must be available without the TCP provider'}
 } finally { $listener.Stop() }
}
& {
 $ownershipRoot=Join-Path (Split-Path $PSScriptRoot -Parent) 'tools\turzx_side_screen'
 $script:ownershipCommand='python.exe -u "'+(Join-Path $ownershipRoot 'metrics_agent.py')+'" --port 18766'
 function Get-NetTCPConnection { [CmdletBinding()]param($State,$LocalPort) [pscustomobject]@{OwningProcess=123} }
 function Get-CimInstance { [CmdletBinding()]param($ClassName,$Filter,$OperationTimeoutSec) [pscustomobject]@{Name='python.exe';CommandLine=$script:ownershipCommand} }
 function Test-MetricsProcessActive {param($ProcessId) $true }
 $endpoint=[pscustomobject]@{HostName='127.0.0.1';Port=18766}
 if(-not(Get-TurzxMetricsEndpointOwnership -SideRoot $ownershipRoot -Endpoint $endpoint).Managed){throw 'A live canonical collector must be reusable'}
 $script:ownershipCommand='python.exe -u E:\deleted-worktree\tools\turzx_side_screen\metrics_agent.py --port 18766'
 $ownership=Get-TurzxMetricsEndpointOwnership -SideRoot $ownershipRoot -Endpoint $endpoint
 if($ownership.Managed-or$ownership.Reason-notmatch 'unexpected-agent-source pid=123'){throw 'Healthy HTTP from another checkout must not prove collector ownership'}
 $script:ownershipCommand='python.exe -u "'+(Join-Path $ownershipRoot 'metrics_agent.py')+'.old" --port 18766'
 if((Get-TurzxMetricsEndpointOwnership -SideRoot $ownershipRoot -Endpoint $endpoint).Managed){throw 'A source path prefix must not prove collector ownership'}
 function Get-NetTCPConnection { [CmdletBinding()]param($State,$LocalPort) @([pscustomobject]@{OwningProcess=123},[pscustomobject]@{OwningProcess=456}) }
 if((Get-TurzxMetricsEndpointOwnership -SideRoot $ownershipRoot -Endpoint $endpoint).Managed){throw 'Multiple listener owners must not be silently accepted'}
}
& {
 $recoveryRoot=Join-Path ([IO.Path]::GetTempPath()) ('turzx-metrics-'+[guid]::NewGuid().ToString('N'))
 $script:agentActive=$true; $script:portAvailable=$false; $script:launches=0; $script:stops=@()
 $created=[DateTime]::UtcNow.AddMinutes(-2); $script:metricsStarted=$created
 function Get-TurzxMetricsEndpoint {param($ConfigPath) if($ConfigPath-ne(Join-Path $recoveryRoot 'config.json')){throw 'Maintenance must use its SideRoot endpoint'}; [pscustomobject]@{HostName='127.0.0.1';Port=18766} }
 function Get-CimInstance {
  [CmdletBinding()]param($ClassName,$Filter,$OperationTimeoutSec)
  $agent=Join-Path $recoveryRoot 'metrics_agent.py'
  if($script:agentActive){[pscustomobject]@{Name='python.exe';ProcessId=123;CreationDate=$created;CommandLine="python.exe -u `"$agent`""}}
  [pscustomobject]@{Name='python.exe';ProcessId=456;CommandLine='python.exe -u E:\other\metrics_agent.py'}
  [pscustomobject]@{Name='python.exe';ProcessId=457;CommandLine="python.exe -u `"$agent.old`""}
  [pscustomobject]@{Name='python.exe';ProcessId=458;CommandLine="python.exe -u E:\other\helper.py `"$agent`""}
 }
 function Get-Process {
  [CmdletBinding()]param($Id)
  $p=[pscustomobject]@{Id=$Id;Handle=1;HasExited=-not $script:agentActive;StartTime=$script:metricsStarted}
  $p | Add-Member ScriptMethod Kill { $script:stops += $this.Id }
  $p | Add-Member ScriptMethod Dispose {}
  $p
 }
 function Test-MetricsProcessActive {param($ProcessId) $script:agentActive }
 function Test-MetricsEndpointBind {param($Port,$HostName) $script:portAvailable }
 function Test-PythonModules {param($Path,$Modules) $true }
 function Get-NetTCPConnection { [CmdletBinding()]param($State,$LocalPort) [pscustomobject]@{LocalPort=18766;OwningProcess=123} }
 function Start-HiddenProcess {param($FilePath,$WorkingDirectory,$ArgumentList,$RedirectStandardOutput,$RedirectStandardError) $script:launches++; [pscustomobject]@{Id=789} }
 try {
  $script:metricsStarted=$created.AddSeconds(1)
  if(Get-SnapshotProcess ([pscustomobject]@{ProcessId=123;CreationDate=$created})){throw 'A reused PID must not be a stop target'}
  $script:metricsStarted=$created
  $blocked=Invoke-TurzxMetricsAgentMaintenance -SideRoot $recoveryRoot -PythonPath 'fake-python' -Restart
  if($blocked.Status-notmatch 'remainingPids=123 metricsPort=18766 metricsPortOwners=123' -or $script:launches-ne0 -or ($script:stops -join ',')-ne'123'){throw 'Only the project collector may be retried; a live owner blocks replacement'}
  $script:agentActive=$false
  $blocked=Invoke-TurzxMetricsAgentMaintenance -SideRoot $recoveryRoot -PythonPath 'fake-python' -Restart
  if($script:launches-ne0){throw 'An unreleased port must block replacement even after process exit'}
  $script:portAvailable=$true
  $started=Invoke-TurzxMetricsAgentMaintenance -SideRoot $recoveryRoot -PythonPath 'fake-python' -Restart
  if($script:launches-ne1 -or $started.Process.Id-ne789 -or ($script:stops -join ',')-ne'123'){throw 'A later retry may start once after the old PID and port have cleared'}
  $script:launches=0
  $script:agentActive=$true; $script:portAvailable=$false; $script:polls=0
  function Start-Sleep {param($Milliseconds) $script:polls++; $script:agentActive=$script:polls-lt2; $script:portAvailable=$script:polls-ge3 }
  $started=Invoke-TurzxMetricsAgentMaintenance -SideRoot $recoveryRoot -PythonPath 'fake-python' -Restart
  if($script:launches-ne1 -or $started.Process.Id-ne789 -or $script:polls-ne3){throw 'Delayed PID exit and port release must allow replacement in the same maintenance attempt'}
  if(($script:stops -join ',')-ne'123,123'){throw 'A retry must stop only the exact collector entry point and ignore its completed PID.'}

  function Get-TurzxMetricsProgress { param($Endpoint) $script:progress }
  $script:agentActive=$true; $script:portAvailable=$false; $script:launches=0; $script:stops=@()
  $probe=@{ ProcessId=123; Sequence=8; UtcTicks=[DateTime]::UtcNow.Ticks }
  $script:progress=[pscustomobject]@{ ProcessId=123; Sequence=9; AgeSeconds=0.4 }
  $result=Invoke-TurzxMetricsAgentMaintenance -SideRoot $recoveryRoot -PythonPath 'fake-python' -RecoveryProbe $probe
  if($result.Status-notmatch '^skipped collector advancing' -or $script:stops.Count -or $script:launches){throw 'A sample published before the worker recheck must cancel recovery.'}
  "PASS advancing skip: $($result.Status)"

  $script:progress.ProcessId=456
  $result=Invoke-TurzxMetricsAgentMaintenance -SideRoot $recoveryRoot -PythonPath 'fake-python' -RecoveryProbe $probe
  if($result.Status-ne'skipped health PID changed' -or $script:stops.Count -or $script:launches){throw 'A mismatched service PID must block recovery.'}

  $earlierProbe=@{ ProcessId=123; Sequence=8; UtcTicks=$created.AddSeconds(-1).Ticks }
  $result=Invoke-TurzxMetricsAgentMaintenance -SideRoot $recoveryRoot -PythonPath 'fake-python' -RecoveryProbe $earlierProbe
  if($result.Status-ne'skipped collector changed' -or $script:stops.Count -or $script:launches){throw 'A new collector with a reused PID must survive an old probe.'}

  $script:progress=$null
  $blindProbe=@{ ProcessId=123; Sequence=-1; UtcTicks=[DateTime]::UtcNow.AddSeconds(-31).Ticks }
  @{at=[DateTime]::UtcNow.ToString('o')} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $recoveryRoot 'out/live.snapshot.json')
  $result=Invoke-TurzxMetricsAgentMaintenance -SideRoot $recoveryRoot -PythonPath 'fake-python' -RecoveryProbe $blindProbe
  if($result.Status-ne'skipped collector stall no longer confirmed' -or $script:stops.Count -or $script:launches){throw 'A current local snapshot must protect an agent with unavailable HTTP.'}
  "PASS unavailable health with advancing file: $($result.Status)"

  $script:progress=[pscustomobject]@{ ProcessId=123; Sequence=8; AgeSeconds=31 }
  $script:polls=0
  $result=Invoke-TurzxMetricsAgentMaintenance -SideRoot $recoveryRoot -PythonPath 'fake-python' -RecoveryProbe $probe
  if($result.Process.Id-ne789 -or ($script:stops -join ',')-ne'123' -or $script:launches-ne1){throw 'An unchanged stall must replace only the verified owner.'}
  "PASS same PID stall restart: stopped pid=$($script:stops[0]); $($result.Status)"

  $script:stops=@(); $script:launches=0
  $goneProbe=@{ ProcessId=123; Sequence=-1; UtcTicks=0L }
  $result=Invoke-TurzxMetricsAgentMaintenance -SideRoot $recoveryRoot -PythonPath 'fake-python' -RecoveryProbe $goneProbe
  if($result.Process.Id-ne789 -or $script:stops.Count -or $script:launches-ne1){throw 'A gone collector must start on the released port without a stop.'}
  "PASS gone start: $($result.Status)"

  $script:progress=$null; $script:agentActive=$true; $script:portAvailable=$true; $script:polls=0; $script:launches=0
  function Get-NetTCPConnection { [CmdletBinding()]param($State,$LocalPort) }
  @{at=[DateTime]::UtcNow.AddMinutes(-2).ToString('o')} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $recoveryRoot 'out/live.snapshot.json')
  $result=Invoke-TurzxMetricsAgentMaintenance -SideRoot $recoveryRoot -PythonPath 'fake-python' -RecoveryProbe $blindProbe
  if($result.Process.Id-ne789 -or ($script:stops -join ',')-ne'123' -or $script:launches-ne1){throw 'The exact stalled collector can be recovered when health and the listener are both gone.'}
  "PASS prolonged unavailable health and expired file: stopped pid=$($script:stops[0]); $($result.Status)"
 } finally { if(Test-Path -LiteralPath $recoveryRoot){Remove-Item -LiteralPath $recoveryRoot -Recurse -Force} }
}
'Endpoint regression passed: kernel completion, exclusive bind and independent collector recovery.'
