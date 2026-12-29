param(
    [string]$Root = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path,
    [string]$TaskName = "TURZX SideScreen",
    [string]$ResumeTaskName = "TURZX SideScreen Resume",
    [string]$Port = "",
    [int]$IntervalMs = 3000,
    [switch]$HybridRefresh = $true,
    [switch]$FullFrame,
    [switch]$DoNotDisableOldTasks,
    [switch]$CreateShortcuts
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$portWasExplicit = $PSBoundParameters.ContainsKey('Port')
. (Join-Path $Root 'tools\turzx_side_screen\PanelDevicePolicy.ps1')
$Port = Get-TurzxConfiguredPort -Root $Root -Port $Port
if ($FullFrame) { $HybridRefresh = $false }

. (Join-Path $PSScriptRoot 'Elevation.ps1')
if (-not (Test-ProjectAdministrator)) { Invoke-ProjectElevated (New-ProjectInvocation $PSCommandPath $PSBoundParameters); exit $LASTEXITCODE }

$Root = (Resolve-Path $Root).Path
$script = Join-Path $Root "tools\turzx_side_screen\StartSideScreenWatchdog.ps1"
$launcher = Join-Path $Root "tools\turzx_side_screen\StartSideScreenWatchdog-Hidden.vbs"
if (!(Test-Path -LiteralPath $script)) {
    throw "Missing watchdog script: $script"
}
if (!(Test-Path -LiteralPath $launcher)) {
    throw "Missing watchdog hidden launcher: $launcher"
}

$checker = Join-Path $Root "scripts\check-runtime.ps1"
if (Test-Path -LiteralPath $checker) {
    powershell -NoProfile -ExecutionPolicy Bypass -File $checker -Root $Root
    if ($LASTEXITCODE -ne 0) {
        throw "Runtime check failed. Startup task was not installed."
    }
}

$workingDir = Split-Path -Parent $script
$wscriptPath = Join-Path $env:WINDIR "System32\wscript.exe"
$refreshArguments = ""
if ($HybridRefresh) { $refreshArguments += " -HybridRefresh" }
$portArguments = if ($portWasExplicit) { ' -Port "{0}"' -f $Port } else { '' }
$launcherArguments = ('"{0}" -Root "{1}"{2} -IntervalMs {3}{4}' -f $launcher, $Root, $portArguments, $IntervalMs, $refreshArguments)
$action = New-ScheduledTaskAction `
    -Execute $wscriptPath `
    -Argument $launcherArguments `
    -WorkingDirectory $workingDir

$trigger = New-ScheduledTaskTrigger -AtLogOn
$principal = New-ScheduledTaskPrincipal `
    -UserId ("{0}\{1}" -f $env:USERDOMAIN, $env:USERNAME) `
    -LogonType Interactive `
    -RunLevel Highest

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -MultipleInstances IgnoreNew `
    -RestartCount 999 `
    -RestartInterval (New-TimeSpan -Minutes 1) `
    -ExecutionTimeLimit (New-TimeSpan -Hours 0)
$settings.Priority = 5

Register-ScheduledTask `
    -TaskName $TaskName `
    -Action $action `
    -Trigger $trigger `
    -Principal $principal `
    -Settings $settings `
    -Description ("Start TURZX SideScreen from {0}" -f $Root) `
    -Force | Out-Null

. (Join-Path $PSScriptRoot '..\tools\turzx_side_screen\PanelMachinePowerPolicy.ps1')
Set-TurzxMachinePowerPolicy -Root $Root -Port $Port -PinPort:$portWasExplicit

# Resume is owned exclusively by the long-running watchdog.
# Disable the legacy event task if an older installation left it behind.  It
# used to force-kill the watchdog and restart a USB device concurrently with
# the main owner, which is unsafe during display/USB topology instability.
$legacyResumeTask = Get-ScheduledTask -TaskName $ResumeTaskName -ErrorAction SilentlyContinue
if ($null -ne $legacyResumeTask -and $legacyResumeTask.State -ne "Disabled") {
    Disable-ScheduledTask -TaskName $ResumeTaskName -ErrorAction Stop | Out-Null
    Write-Host "Disabled legacy resume recovery task: $ResumeTaskName"
}

if (-not $DoNotDisableOldTasks) {
    foreach ($oldTask in @("TURZX WeatherFix", "TURZX_88inch_AdminStart")) {
        $existing = Get-ScheduledTask -TaskName $oldTask -ErrorAction SilentlyContinue
        if ($existing) {
            Disable-ScheduledTask -TaskName $oldTask -ErrorAction SilentlyContinue | Out-Null
            Write-Host "Disabled old startup task: $oldTask"
        }
    }
}

$shortcutScript = Join-Path $Root "scripts\create-desktop-shortcut.ps1"
if ($CreateShortcuts -and (Test-Path -LiteralPath $shortcutScript)) {
    try {
        $shortcutArguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $shortcutScript, '-Root', $Root, '-IntervalMs', [string]$IntervalMs)
        if ($portWasExplicit) { $shortcutArguments += @('-Port', $Port) }
        powershell @shortcutArguments | Out-Host
    }
    catch {
        Write-Warning ("Startup task installed, but shortcut creation failed: {0}" -f $_.Exception.Message)
    }
}

Get-ScheduledTask | Where-Object { $_.TaskName -in @($TaskName, $ResumeTaskName, "TURZX WeatherFix", "TURZX_88inch_AdminStart") } |
    Select-Object TaskName, State, @{Name="RunLevel";Expression={$_.Principal.RunLevel}},
        @{Name="Action";Expression={($_.Actions | ForEach-Object { $_.Execute + " " + $_.Arguments }) -join " | "}} |
    Format-List

Write-Host "Installed highest-privilege startup task: $TaskName"
Write-Host "Resume recovery owner: main watchdog (legacy task disabled)"
Write-Host "Root: $Root"
