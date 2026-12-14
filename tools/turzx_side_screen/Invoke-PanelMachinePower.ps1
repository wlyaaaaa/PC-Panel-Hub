param(
    [Parameter(Mandatory)][ValidateSet('Boot', 'Shutdown')][string]$Phase,
    [Parameter(Mandatory)][ValidatePattern('^COM[1-9][0-9]*$')][string]$Port,
    [string]$BindingPath,
    [switch]$PinPort,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PanelMachinePowerPolicy.ps1')
. (Join-Path $PSScriptRoot 'PanelDevicePolicy.ps1')
. (Join-Path $PSScriptRoot 'HS2ActiveRecoveryPolicy.ps1')
. (Join-Path $PSScriptRoot 'SideScreenDisplayPowerPolicy.ps1')

$logPath = Join-Path $PSScriptRoot "$Phase.log"
function Write-MachinePowerLog([string]$Message) {
    $line = "{0:o} phase={1} {2}" -f [DateTime]::UtcNow, $Phase, $Message
    Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8
    Write-Host $line
}
Set-Content -LiteralPath $logPath -Value '' -Encoding UTF8
Write-MachinePowerLog "localSystem=$([Security.Principal.WindowsIdentity]::GetCurrent().IsSystem) dryRun=$($DryRun.IsPresent)"

$mutex = $null
$ownsMutex = $false
$turzxFailed = $false
try {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        try {
            # Older installs always supplied the configured port, even in automatic mode.
            $endpoint = Get-TurzxNativeSerialEndpoint -Port $(if ($PinPort) { $Port })
            if ($Phase -eq 'Shutdown' -and -not $DryRun) { Assert-TurzxStreamStopped }
            break
        }
        catch {
            if ($clock.ElapsedMilliseconds -ge 6000 -or $DryRun) { throw }
            Start-Sleep -Milliseconds 250
        }
    } while ($true)
    # Cold device discovery can outlast logon. Only claim an unowned startup
    # for the actual write; an existing watchdog takes precedence.
    if ($Phase -eq 'Boot' -and -not $DryRun) {
        try { $mutex = [Threading.Mutex]::new($true, 'Global\TURZX.SideScreen.Watchdog', [ref]$ownsMutex) }
        catch [UnauthorizedAccessException] { $ownsMutex = $false }
        if (-not $ownsMutex) {
            Write-MachinePowerLog "TURZX skipped: watchdog already owns startup. elapsedMs=$($clock.ElapsedMilliseconds)"
            return
        }
        Assert-TurzxStreamStopped
    }
    $options = @('--port', $endpoint.Port, '--brightness', '0', '--rjcp-dll', (Join-Path $PSScriptRoot 'RJCP.SerialPortStream.dll'))
    if ($Phase -eq 'Shutdown') { $options += '--blank' }
    if ($DryRun) { $options += '--dry-run' }
    $receipt = & (Join-Path $PSScriptRoot 'TURZX.SideScreen.Power.exe') @options
    if ($LASTEXITCODE -ne 0) { throw "TURZX power command failed: $LASTEXITCODE" }
    Write-MachinePowerLog "$receipt elapsedMs=$($clock.ElapsedMilliseconds)"
}
catch {
    $turzxFailed = $true
    Write-MachinePowerLog "TURZX failed: $($_.Exception.Message)"
}
finally {
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
}
if ($Phase -eq 'Shutdown' -and -not $DryRun) {
    try {
        $result = Invoke-HS2DisplayOff -BindingPath $BindingPath | Out-String
        Write-MachinePowerLog ('HS2 ' + $result.Trim())
    }
    catch { Write-MachinePowerLog "HS2 skipped or failed: $($_.Exception.Message)" }
}
if ($turzxFailed) { exit 1 }
