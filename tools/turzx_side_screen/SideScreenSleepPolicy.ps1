function New-SideScreenSleepWorker {
    param([string]$Side, [scriptblock]$OnSuspend, [object[]]$SuspendArguments)

    $worker = [PowerShell]::Create()
    $worker.Runspace = [RunspaceFactory]::CreateRunspace()
    $worker.Runspace.ThreadOptions = 'ReuseThread'
    $worker.Runspace.Open()
    [void]$worker.AddScript({
        param($Side)
        $ErrorActionPreference = 'Stop'
        . (Join-Path $Side 'HS2ActiveRecoveryPolicy.ps1')
        . (Join-Path $Side 'SideScreenDisplayPowerPolicy.ps1')
        . (Join-Path $Side 'PanelMachinePowerPolicy.ps1')
        . (Join-Path $Side 'PanelDevicePolicy.ps1')
    }.ToString()).AddArgument($Side).Invoke()
    if ($worker.HadErrors) { throw $worker.Streams.Error[0] }
    $worker.Commands.Clear()
    [void]$worker.AddScript($OnSuspend.ToString())
    foreach ($argument in $SuspendArguments) { [void]$worker.AddArgument($argument) }
    return $worker
}

function Start-SideScreenSleepReceiver {
    param([string]$Side, [string]$Root, [string]$Port, [int]$ServicePort, [string]$BindingPath)

    if (-not ('SideScreenSleepReceiver' -as [type])) {
        Add-Type -Path (Join-Path $Side 'SideScreenSleepReceiver.cs') -ReferencedAssemblies @(
            'System.dll', 'System.Windows.Forms.dll', [PowerShell].Assembly.Location)
    }
    $out = Join-Path $Side 'out'
    $receiver = [SideScreenSleepReceiver]::new((Join-Path $out 'side-screen-sleep.latest.log'))
    Initialize-HS2DeviceNativeMethods | Out-Null
    & (Join-Path $Side 'SetTurzxBrightness.ps1') -Root $Root -Port $Port -Brightness 0 -DryRun | Out-Null
    $turzx = New-SideScreenSleepWorker -Side $Side -OnSuspend {
        param($Receiver, $Side, $Root, $Port)
        $ErrorActionPreference = 'Stop'
        try {
            if (-not [Threading.Monitor]::TryEnter($Receiver.StackGate, 850)) { throw 'stack launch still holds its gate' }
            try {
                if (-not $Receiver.WorkAllowed) { throw 'sleep notification deadline reached' }
                $stack = $Receiver.StackProcess
                if ($stack -and -not $stack.HasExited) {
                    $stack.Kill()
                    if (-not $stack.WaitForExit(200)) { throw 'stack launch process did not exit in time' }
                }
            }
            finally { [Threading.Monitor]::Exit($Receiver.StackGate) }

            $out = Join-Path $Side 'out'
            $streams = @(Get-Process 'TURZX.SideScreen.Stream*' -ErrorAction SilentlyContinue)
            foreach ($stream in $streams) {
                if ($stream.HasExited) { continue }
                if (-not $stream.Path -or (Split-Path -Parent $stream.Path) -ine $out) {
                    throw 'another installation owns a TURZX stream'
                }
                $stream.Kill()
                if (-not $stream.WaitForExit(250)) { throw 'TURZX frame stream did not release COM in time' }
            }
            $endpoint = Get-TurzxNativeSerialEndpoint -Port $Port
            Assert-TurzxStreamStopped
            if (-not $Receiver.WorkAllowed) { throw 'sleep notification deadline reached' }
            & (Join-Path $out 'TURZX.SideScreen.Power.exe') --port $endpoint.Port --brightness 0 `
                --rjcp-dll (Join-Path $Root 'RJCP.SerialPortStream.dll')
            if ($LASTEXITCODE -ne 0) { throw "brightness command failed with exit code $LASTEXITCODE" }
        }
        catch { "failed: $($_.Exception.Message)" }
    } -SuspendArguments @($receiver, $Side, $Root, $Port)
    $hs2 = New-SideScreenSleepWorker -Side $Side -OnSuspend {
        param($ServicePort, $BindingPath)
        $ErrorActionPreference = 'Stop'
        try {
            Invoke-HS2DisplayOff -BindingPath $BindingPath -ServicePort $ServicePort
        }
        catch { "failed: $($_.Exception.Message)" }
    } -SuspendArguments @($ServicePort, $BindingPath)
    $receiver.Start(@($turzx, $hs2))
    return $receiver
}
